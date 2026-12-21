//! SDL 后端窗口: generic/window.zig 契约的 SDL 实现。
//! 只做错误检查、RAII 与窄接口; SDL_Window* 不越过本模块。
//! create 从 GenericWindow 描述符构建: 标题(拷贝为 C 串)、尺寸、位置、
//! 最小/最大尺寸、EWindowFlags → SDL 原生标志映射。

const std = @import("std");
const c = @import("bindings.zig");
const gw = @import("generic").window;

pub const Size = gw.Size;
pub const Error = error{WindowCreationFailed};

pub const Window = struct {
    ptr: *c.SDL_Window,

    pub fn create(desc: *const gw.GenericWindow) Error!Window {
        // 标题: SDL_CreateWindow 需要 C 串; 拷贝到栈缓冲加 '\0'(创建后 SDL 自行持有)。
        var title_buf: [512]u8 = undefined;
        const title_z: [*:0]const u8 = blk: {
            const len = @min(desc.title.len, title_buf.len - 1);
            @memcpy(title_buf[0..len], desc.title[0..len]);
            title_buf[len] = 0;
            break :blk @ptrCast(&title_buf);
        };

        var sdl_flags: c.SDL_WindowFlags = 0;
        // EWindowFlags → SDL 窗口标志映射(有直接对应关系的部分):
        if (desc.flags.contains(.is_resizable)) sdl_flags |= c.SDL_WINDOW_RESIZABLE;
        if (desc.flags.contains(.is_fullscreen)) sdl_flags |= c.SDL_WINDOW_FULLSCREEN;
        if (desc.flags.contains(.is_always_on_top)) sdl_flags |= c.SDL_WINDOW_ALWAYS_ON_TOP;
        if (desc.flags.contains(.is_transparent)) sdl_flags |= c.SDL_WINDOW_TRANSPARENT;
        if (desc.flags.contains(.is_modal)) sdl_flags |= c.SDL_WINDOW_MODAL;
        if (!desc.flags.contains(.is_decorated)) sdl_flags |= c.SDL_WINDOW_BORDERLESS;
        if (!desc.flags.contains(.is_visible)) sdl_flags |= c.SDL_WINDOW_HIDDEN;
        // 无 SDL 直接标志的项(is_minimizable/is_maximizable/is_moveable/is_closable/
        // is_focusable/is_active)由窗口管理策略层实现, 不参与原生标志。

        const w: c_int = @intCast(desc.size.width);
        const h: c_int = @intCast(desc.size.height);
        var bounds: c.SDL_Rect = undefined;
        const win = c.SDL_CreateWindow(title_z, w, h, sdl_flags) orelse {
            std.debug.print("SDL_CreateWindow failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.WindowCreationFailed;
        };
        // 窗口大于显示器可用区域时收缩到可用区域内; 位置缺省时在可用区域内居中。
        // (布局为锚点/相对驱动, 窗口尺寸变化后 UI 会自适应重排)
        if (c.SDL_GetDisplayUsableBounds(c.SDL_GetPrimaryDisplay(), &bounds)) {
            var rw = w;
            var rh = h;
            if (rw > bounds.w) rw = bounds.w;
            if (rh > bounds.h) rh = bounds.h;
            if (rw != w or rh != h) _ = c.SDL_SetWindowSize(win, rw, rh);
            if (desc.pos.x == 0 and desc.pos.y == 0) {
                _ = c.SDL_SetWindowPosition(win, bounds.x + @divTrunc(bounds.w - rw, 2), bounds.y + @divTrunc(bounds.h - rh, 2));
            }
        }
        const self = Window{ .ptr = win };

        // 显式位置。
        if (desc.pos.x != 0 or desc.pos.y != 0) {
            _ = c.SDL_SetWindowPosition(win, @intFromFloat(desc.pos.x), @intFromFloat(desc.pos.y));
        }
        // 尺寸约束({0,0} = 不限制)。
        if (desc.min_size.width != 0 or desc.min_size.height != 0) {
            _ = c.SDL_SetWindowMinimumSize(win, @intCast(desc.min_size.width), @intCast(desc.min_size.height));
        }
        if (desc.max_size.width != 0 or desc.max_size.height != 0) {
            _ = c.SDL_SetWindowMaximumSize(win, @intCast(desc.max_size.width), @intCast(desc.max_size.height));
        }
        return self;
    }

    pub fn destroy(self: *Window) void {
        c.SDL_DestroyWindow(self.ptr);
        self.ptr = undefined;
    }

    /// 后端原生窗口 id(SDL windowID); 与 InputEvent.window 对齐。
    pub fn id(self: *const Window) u64 {
        return @intCast(c.SDL_GetWindowID(self.ptr));
    }

    /// 像素尺寸(HiDPI 下实际后备缓冲尺寸; 渲染目标坐标系)。
    pub fn sizeInPixels(self: *const Window) Size {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(self.ptr, &w, &h);
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    /// 逻辑尺寸(点; 输入/布局坐标系)。
    pub fn sizeInPoints(self: *const Window) Size {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.ptr, &w, &h);
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    /// DPI 缩放(像素 / 点)。
    pub fn displayScale(self: *const Window) f32 {
        return c.SDL_GetWindowDisplayScale(self.ptr);
    }

    pub fn setTitle(self: *Window, title: [*:0]const u8) void {
        _ = c.SDL_SetWindowTitle(self.ptr, title);
    }

    pub fn getTitle(self: *const Window) []const u8 {
        return std.mem.span(c.SDL_GetWindowTitle(self.ptr));
    }

    // 窗口状态控制(自绘标题栏按钮用)
    pub fn minimize(self: *Window) void {
        _ = c.SDL_MinimizeWindow(self.ptr);
    }
    pub fn maximize(self: *Window) void {
        _ = c.SDL_MaximizeWindow(self.ptr);
    }
    pub fn restore(self: *Window) void {
        _ = c.SDL_RestoreWindow(self.ptr);
    }
};
