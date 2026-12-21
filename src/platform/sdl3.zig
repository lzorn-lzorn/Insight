//! SDL3 薄封装层（platform 层）。
//! 底层符号由 `zig translate-c` 从 SDL 3.5.3 头文件一次性生成（sdl3_bindings.zig，
//! 随 external/SDL 版本固定）；本文件只做错误检查、RAII 与更符合 Zig 习惯的窄接口。
//! 不包含任何 UI/文档逻辑 —— 这是架构里 Platform 层的边界。

const std = @import("std");

/// 原始 C 绑定（translate-c 生成，勿手改）。
pub const c = @import("sdl3_bindings.zig");

pub const Error = error{
    InitFailed,
    WindowCreationFailed,
    GpuDeviceCreationFailed,
    GpuClaimFailed,
};

pub fn lastError() []const u8 {
    return std.mem.span(c.SDL_GetError());
}

/// SDL 生命周期上下文（init / quit）。
pub const Context = struct {
    pub fn init(flags: c.SDL_InitFlags) Error!Context {
        if (!c.SDL_Init(flags)) {
            std.debug.print("SDL_Init failed: {s}\n", .{lastError()});
            return error.InitFailed;
        }
        return .{};
    }

    pub fn deinit(self: *Context) void {
        _ = self;
        c.SDL_Quit();
    }
};

pub const Window = struct {
    ptr: *c.SDL_Window,

    pub fn create(title: [*:0]const u8, w: c_int, h: c_int, flags: c.SDL_WindowFlags) Error!Window {
        const win = c.SDL_CreateWindow(title, w, h, flags) orelse {
            std.debug.print("SDL_CreateWindow failed: {s}\n", .{lastError()});
            return error.WindowCreationFailed;
        };
        return .{ .ptr = win };
    }

    pub fn destroy(self: *Window) void {
        c.SDL_DestroyWindow(self.ptr);
        self.ptr = undefined;
    }

    pub fn sizeInPixels(self: *Window) struct { w: u32, h: u32 } {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(self.ptr, &w, &h);
        return .{ .w = @intCast(w), .h = @intCast(h) };
    }
};

/// SDL_GPU 设备：只封装本阶段需要的创建/认领/帧循环原语。
pub const Gpu = struct {
    ptr: *c.SDL_GPUDevice,

    pub fn create(debug: bool) Error!Gpu {
        // Windows: D3D12(DXIL) / Vulkan(SPIRV)；后续跨平台再按平台追加 MSL/METALLIB。
        const formats: c.SDL_GPUShaderFormat = c.SDL_GPU_SHADERFORMAT_DXIL | c.SDL_GPU_SHADERFORMAT_SPIRV;
        const dev = c.SDL_CreateGPUDevice(formats, debug, null) orelse {
            std.debug.print("SDL_CreateGPUDevice failed: {s}\n", .{lastError()});
            return error.GpuDeviceCreationFailed;
        };
        return .{ .ptr = dev };
    }

    pub fn driver(self: *Gpu) []const u8 {
        return std.mem.span(c.SDL_GetGPUDeviceDriver(self.ptr));
    }

    pub fn claimWindow(self: *Gpu, window: *Window) Error!void {
        if (!c.SDL_ClaimWindowForGPUDevice(self.ptr, window.ptr)) {
            std.debug.print("SDL_ClaimWindowForGPUDevice failed: {s}\n", .{lastError()});
            return error.GpuClaimFailed;
        }
    }

    pub fn destroy(self: *Gpu) void {
        c.SDL_DestroyGPUDevice(self.ptr);
        self.ptr = undefined;
    }

    /// 一帧的上下文：command buffer + swapchain 纹理。
    pub const Frame = struct {
        cmd: *c.SDL_GPUCommandBuffer,
        swapchain: *c.SDL_GPUTexture,
        width: u32,
        height: u32,
    };

    /// 取 command buffer 并等待 swapchain（vsync 阻塞）。
    /// 窗口最小化等拿不到 swapchain 时返回 null，调用方跳过本帧。
    pub fn beginFrame(self: *Gpu, window: *Window) ?Frame {
        const cmd = c.SDL_AcquireGPUCommandBuffer(self.ptr) orelse return null;
        var tex: ?*c.SDL_GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window.ptr, &tex, &w, &h)) {
            _ = c.SDL_SubmitGPUCommandBuffer(cmd);
            return null;
        }
        return .{ .cmd = cmd, .swapchain = tex.?, .width = w, .height = h };
    }

    pub fn submit(self: *Gpu, cmd: *c.SDL_GPUCommandBuffer) void {
        _ = self;
        _ = c.SDL_SubmitGPUCommandBuffer(cmd);
    }
};

/// 清屏 render pass：本里程碑唯一的 GPU 工作，用于验证
/// 设备 → command buffer → swapchain → pass → submit 整条链路。
pub fn clearPass(cmd: *c.SDL_GPUCommandBuffer, swapchain: *c.SDL_GPUTexture, color: c.SDL_FColor) void {
    var target: c.SDL_GPUColorTargetInfo = .{
        .texture = swapchain,
        .clear_color = color,
        .load_op = c.SDL_GPU_LOADOP_CLEAR,
        .store_op = c.SDL_GPU_STOREOP_STORE,
    };
    const pass = c.SDL_BeginGPURenderPass(cmd, &target, 1, null) orelse return;
    c.SDL_EndGPURenderPass(pass);
}

pub const Event = c.SDL_Event;
pub fn pollEvent(out: *Event) bool {
    return c.SDL_PollEvent(out);
}

// 常用常量（Zig 0.17 无隐式整数转换，统一成目标类型便于 switch/比较）。
pub const EV_QUIT: u32 = @intCast(c.SDL_EVENT_QUIT);
pub const EV_KEY_DOWN: u32 = @intCast(c.SDL_EVENT_KEY_DOWN);
pub const SCANCODE_ESCAPE: c.SDL_Scancode = @intCast(c.SDL_SCANCODE_ESCAPE);
