//! SDL_GPU 薄封装(generic/sdl 后端内部; 被 rhi.zig 使用)。
//!
//! 覆盖 design.md Part A §6.3 帧流程需要的全部原语, 以及完整单后端 RHI
//! (Part E, 蓝本 Rhi.h)所需的状态面: 完整混合/深度模板/光栅化/多重采样/
//! 呈现模式/Fence 同步。所有 SDL 结构体组装集中在本文件, rhi.zig 只做枚举映射。
//!
//! 边界:
//!   - 所有 GPU 调用只出现在 UI 线程(Part A §2.2: SDL_GPU 设备非线程安全);
//!   - 本模块不决定 pass 全局顺序 —— 顺序由 FramePlan 层排定(Part B 评审 5);
//!   - 资源生命周期: 创建失败报错, 释放走 release* 系列; 引用计数与延迟删除
//!     是 TexturePool 的职责(Part A §6.4)。
//! 不含任何 UI/文档逻辑。

const std = @import("std");
const builtin = @import("builtin");
const c = @import("bindings.zig");
const window = @import("window.zig");

pub const Error = error{
    GpuDeviceCreationFailed,
    GpuClaimFailed,
    GpuResourceCreationFailed,
};

/// 常用纹理格式(类型化常量, 便于直接传参).
pub const FORMAT_R8_UNORM: c.SDL_GPUTextureFormat = @intCast(c.SDL_GPU_TEXTUREFORMAT_R8_UNORM);
pub const FORMAT_R8G8B8A8_UNORM: c.SDL_GPUTextureFormat = @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM);
pub const FORMAT_D16_UNORM: c.SDL_GPUTextureFormat = @intCast(c.SDL_GPU_TEXTUREFORMAT_D16_UNORM);

pub const SAMPLE_COUNT_1: c.SDL_GPUSampleCount = @intCast(c.SDL_GPU_SAMPLECOUNT_1);

pub const Gpu = struct {
    ptr: *c.SDL_GPUDevice,

    pub fn create(debug: bool) Error!Gpu {
        // 着色器格式按平台选择(构建期 shadercross 产对应后端字节码, Part A §8.2):
        //   Windows → DXIL(D3D12) + SPIRV(Vulkan); macOS/Linux → METALLIB(Metal) + SPIRV(Vulkan)。
        const formats: c.SDL_GPUShaderFormat = switch (builtin.os.tag) {
            .windows => c.SDL_GPU_SHADERFORMAT_DXIL | c.SDL_GPU_SHADERFORMAT_SPIRV,
            else => c.SDL_GPU_SHADERFORMAT_METALLIB | c.SDL_GPU_SHADERFORMAT_MSL | c.SDL_GPU_SHADERFORMAT_SPIRV,
        };
        const dev = c.SDL_CreateGPUDevice(formats, debug, null) orelse {
            std.debug.print("SDL_CreateGPUDevice failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuDeviceCreationFailed;
        };
        return .{ .ptr = dev };
    }

    pub fn driver(self: *Gpu) []const u8 {
        return std.mem.span(c.SDL_GetGPUDeviceDriver(self.ptr));
    }

    pub fn claimWindow(self: *Gpu, win: *window.Window) Error!void {
        if (!c.SDL_ClaimWindowForGPUDevice(self.ptr, win.ptr)) {
            std.debug.print("SDL_ClaimWindowForGPUDevice failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuClaimFailed;
        }
    }

    pub fn destroy(self: *Gpu) void {
        c.SDL_DestroyGPUDevice(self.ptr);
        self.ptr = undefined;
    }

    // ---------------- 呈现 ----------------

    pub fn setSwapchainParameters(
        self: *Gpu,
        win: *window.Window,
        composition: c.SDL_GPUSwapchainComposition,
        present_mode: c.SDL_GPUPresentMode,
    ) bool {
        return c.SDL_SetGPUSwapchainParameters(self.ptr, win.ptr, composition, present_mode);
    }

    pub fn supportsPresentMode(self: *Gpu, win: *window.Window, present_mode: c.SDL_GPUPresentMode) bool {
        return c.SDL_WindowSupportsGPUPresentMode(self.ptr, win.ptr, present_mode);
    }

    // ---------------- 同步(Fence 是唯一全后端 CPU-GPU 同步点) ----------------

    pub fn waitIdle(self: *Gpu) void {
        _ = c.SDL_WaitForGPUIdle(self.ptr);
    }

    pub fn submitFenced(self: *Gpu, cmd: *c.SDL_GPUCommandBuffer) ?*c.SDL_GPUFence {
        _ = self;
        return c.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd);
    }

    pub fn waitFences(self: *Gpu, wait_all: bool, fences: []const ?*c.SDL_GPUFence) bool {
        return c.SDL_WaitForGPUFences(self.ptr, wait_all, fences.ptr, @intCast(fences.len));
    }

    pub fn releaseFence(self: *Gpu, fence: *c.SDL_GPUFence) void {
        c.SDL_ReleaseGPUFence(self.ptr, fence);
    }

    // ---------------- 资源创建 ----------------

    pub fn createBuffer(self: *Gpu, usage: c.SDL_GPUBufferUsageFlags, size: u32) Error!*c.SDL_GPUBuffer {
        const info = c.SDL_GPUBufferCreateInfo{ .usage = usage, .size = size };
        return c.SDL_CreateGPUBuffer(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUBuffer failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    pub fn createTransferBuffer(self: *Gpu, size: u32) Error!*c.SDL_GPUTransferBuffer {
        const info = c.SDL_GPUTransferBufferCreateInfo{
            .usage = @intCast(c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD),
            .size = size,
        };
        return c.SDL_CreateGPUTransferBuffer(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUTransferBuffer failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    /// 2D 纹理(layer=1, mip=1; 离屏目标请加 TEXTUREUSAGE_COLOR_TARGET, 采样请加 SAMPLER).
    pub fn createTexture(
        self: *Gpu,
        format: c.SDL_GPUTextureFormat,
        usage: c.SDL_GPUTextureUsageFlags,
        w: u32,
        h: u32,
        sample_count: c.SDL_GPUSampleCount,
    ) Error!*c.SDL_GPUTexture {
        const info = c.SDL_GPUTextureCreateInfo{
            .type = @intCast(c.SDL_GPU_TEXTURETYPE_2D),
            .format = format,
            .usage = usage,
            .width = w,
            .height = h,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = sample_count,
        };
        return c.SDL_CreateGPUTexture(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUTexture failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    /// 采样器选项(完整状态; SDL 3.4.22 无 ClampToBorder/边界色).
    pub const SamplerOptions = struct {
        min_filter: c.SDL_GPUFilter = @intCast(c.SDL_GPU_FILTER_LINEAR),
        mag_filter: c.SDL_GPUFilter = @intCast(c.SDL_GPU_FILTER_LINEAR),
        mipmap_mode: c.SDL_GPUSamplerMipmapMode = @intCast(c.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR),
        address_mode_u: c.SDL_GPUSamplerAddressMode = @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_REPEAT),
        address_mode_v: c.SDL_GPUSamplerAddressMode = @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_REPEAT),
        address_mode_w: c.SDL_GPUSamplerAddressMode = @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_REPEAT),
        mip_lod_bias: f32 = 0,
        min_lod: f32 = 0,
        max_lod: f32 = 1000,
        max_anisotropy: f32 = 1,
        enable_anisotropy: bool = false,
        enable_compare: bool = false,
        compare_op: c.SDL_GPUCompareOp = @intCast(c.SDL_GPU_COMPAREOP_ALWAYS),
    };

    pub fn createSampler(self: *Gpu, opts: SamplerOptions) Error!*c.SDL_GPUSampler {
        const info = c.SDL_GPUSamplerCreateInfo{
            .min_filter = opts.min_filter,
            .mag_filter = opts.mag_filter,
            .mipmap_mode = opts.mipmap_mode,
            .address_mode_u = opts.address_mode_u,
            .address_mode_v = opts.address_mode_v,
            .address_mode_w = opts.address_mode_w,
            .mip_lod_bias = opts.mip_lod_bias,
            .min_lod = opts.min_lod,
            .max_lod = opts.max_lod,
            .max_anisotropy = opts.max_anisotropy,
            .enable_anisotropy = opts.enable_anisotropy,
            .enable_compare = opts.enable_compare,
            .compare_op = opts.compare_op,
        };
        return c.SDL_CreateGPUSampler(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUSampler failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    /// 从编译产物创建着色器(code 为 .spv/.dxil/.metallib 字节; 生命周期跨创建调用).
    pub fn createShader(
        self: *Gpu,
        stage: c.SDL_GPUShaderStage,
        format: c.SDL_GPUShaderFormat,
        entrypoint: [*:0]const u8,
        code: []const u8,
        num_samplers: u32,
        num_uniform_buffers: u32,
    ) Error!*c.SDL_GPUShader {
        const info = c.SDL_GPUShaderCreateInfo{
            .code_size = code.len,
            .code = code.ptr,
            .entrypoint = entrypoint,
            .format = format,
            .stage = stage,
            .num_samplers = num_samplers,
            .num_uniform_buffers = num_uniform_buffers,
        };
        return c.SDL_CreateGPUShader(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUShader failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    /// 管线参数(完整状态; 默认值即 UI 单管线配置: 预乘 alpha、无深度、无剔除).
    pub const PipelineOptions = struct {
        // 混合
        blend: bool = true,
        color_write_mask: ?c.SDL_GPUColorComponentFlags = null, // null = RGBA 全通道
        src_color_blendfactor: c.SDL_GPUBlendFactor = @intCast(c.SDL_GPU_BLENDFACTOR_SRC_ALPHA),
        dst_color_blendfactor: c.SDL_GPUBlendFactor = @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        color_blend_op: c.SDL_GPUBlendOp = @intCast(c.SDL_GPU_BLENDOP_ADD),
        src_alpha_blendfactor: c.SDL_GPUBlendFactor = @intCast(c.SDL_GPU_BLENDFACTOR_SRC_ALPHA),
        dst_alpha_blendfactor: c.SDL_GPUBlendFactor = @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        alpha_blend_op: c.SDL_GPUBlendOp = @intCast(c.SDL_GPU_BLENDOP_ADD),
        // 深度/模板
        depth_test: bool = false,
        depth_write: bool = false,
        depth_compare: c.SDL_GPUCompareOp = @intCast(c.SDL_GPU_COMPAREOP_LESS_OR_EQUAL),
        depth_format: c.SDL_GPUTextureFormat = FORMAT_D16_UNORM,
        stencil_test: bool = false,
        stencil_front: c.SDL_GPUStencilOpState = .{},
        stencil_back: c.SDL_GPUStencilOpState = .{},
        stencil_compare_mask: u8 = 0,
        stencil_write_mask: u8 = 0,
        // 多重采样
        sample_count: c.SDL_GPUSampleCount = SAMPLE_COUNT_1,
        sample_mask: u32 = 0,
        enable_sample_mask: bool = false,
        alpha_to_coverage: bool = false,
        // 图元/光栅化
        topology: c.SDL_GPUPrimitiveType = @intCast(c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST),
        fill_mode: c.SDL_GPUFillMode = @intCast(c.SDL_GPU_FILLMODE_FILL),
        cull_mode: c.SDL_GPUCullMode = @intCast(c.SDL_GPU_CULLMODE_NONE),
        front_face: c.SDL_GPUFrontFace = @intCast(c.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE),
        depth_bias_enable: bool = false,
        depth_bias_constant: f32 = 0,
        depth_bias_clamp: f32 = 0,
        depth_bias_slope: f32 = 0,
        enable_depth_clip: bool = true,
        // 顶点布局(交错顶点: 一个 slot + 若干 attribute)
        vertex_buffer_descriptions: []const c.SDL_GPUVertexBufferDescription = &.{},
        vertex_attributes: []const c.SDL_GPUVertexAttribute = &.{},
    };

    pub fn createGraphicsPipeline(
        self: *Gpu,
        vertex_shader: *c.SDL_GPUShader,
        fragment_shader: *c.SDL_GPUShader,
        target_format: c.SDL_GPUTextureFormat,
        opts: PipelineOptions,
    ) Error!*c.SDL_GPUGraphicsPipeline {
        const write_mask = opts.color_write_mask orelse
            (c.SDL_GPU_COLORCOMPONENT_R | c.SDL_GPU_COLORCOMPONENT_G | c.SDL_GPU_COLORCOMPONENT_B | c.SDL_GPU_COLORCOMPONENT_A);
        const blend_state = c.SDL_GPUColorTargetBlendState{
            .src_color_blendfactor = opts.src_color_blendfactor,
            .dst_color_blendfactor = opts.dst_color_blendfactor,
            .color_blend_op = opts.color_blend_op,
            .src_alpha_blendfactor = opts.src_alpha_blendfactor,
            .dst_alpha_blendfactor = opts.dst_alpha_blendfactor,
            .alpha_blend_op = opts.alpha_blend_op,
            .color_write_mask = @intCast(write_mask),
            .enable_blend = opts.blend,
            .enable_color_write_mask = true,
        };
        const color_desc = c.SDL_GPUColorTargetDescription{
            .format = target_format,
            .blend_state = blend_state,
        };
        const target_info = c.SDL_GPUGraphicsPipelineTargetInfo{
            .color_target_descriptions = &color_desc,
            .num_color_targets = 1,
            .depth_stencil_format = opts.depth_format,
            .has_depth_stencil_target = opts.depth_test or opts.depth_write or opts.stencil_test,
        };
        const raster = c.SDL_GPURasterizerState{
            .fill_mode = opts.fill_mode,
            .cull_mode = opts.cull_mode,
            .front_face = opts.front_face,
            .depth_bias_constant_factor = opts.depth_bias_constant,
            .depth_bias_clamp = opts.depth_bias_clamp,
            .depth_bias_slope_factor = opts.depth_bias_slope,
            .enable_depth_bias = opts.depth_bias_enable,
            .enable_depth_clip = opts.enable_depth_clip,
        };
        const depth_state = c.SDL_GPUDepthStencilState{
            .compare_op = opts.depth_compare,
            .back_stencil_state = opts.stencil_back,
            .front_stencil_state = opts.stencil_front,
            .compare_mask = opts.stencil_compare_mask,
            .write_mask = opts.stencil_write_mask,
            .enable_depth_test = opts.depth_test,
            .enable_depth_write = opts.depth_write,
            .enable_stencil_test = opts.stencil_test,
        };
        const multisample = c.SDL_GPUMultisampleState{
            .sample_count = opts.sample_count,
            .sample_mask = opts.sample_mask,
            .enable_mask = opts.enable_sample_mask,
            .enable_alpha_to_coverage = opts.alpha_to_coverage,
        };
        const vertex_input = c.SDL_GPUVertexInputState{
            .vertex_buffer_descriptions = if (opts.vertex_buffer_descriptions.len > 0) opts.vertex_buffer_descriptions.ptr else null,
            .num_vertex_buffers = @intCast(opts.vertex_buffer_descriptions.len),
            .vertex_attributes = if (opts.vertex_attributes.len > 0) opts.vertex_attributes.ptr else null,
            .num_vertex_attributes = @intCast(opts.vertex_attributes.len),
        };
        const info = c.SDL_GPUGraphicsPipelineCreateInfo{
            .vertex_shader = vertex_shader,
            .fragment_shader = fragment_shader,
            .vertex_input_state = vertex_input,
            .primitive_type = opts.topology,
            .rasterizer_state = raster,
            .multisample_state = multisample,
            .depth_stencil_state = depth_state,
            .target_info = target_info,
        };
        return c.SDL_CreateGPUGraphicsPipeline(self.ptr, &info) orelse {
            std.debug.print("SDL_CreateGPUGraphicsPipeline failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.GpuResourceCreationFailed;
        };
    }

    // ---------------- 资源释放 ----------------

    pub fn releaseBuffer(self: *Gpu, b: *c.SDL_GPUBuffer) void {
        c.SDL_ReleaseGPUBuffer(self.ptr, b);
    }
    pub fn releaseTransferBuffer(self: *Gpu, tb: *c.SDL_GPUTransferBuffer) void {
        c.SDL_ReleaseGPUTransferBuffer(self.ptr, tb);
    }
    pub fn releaseTexture(self: *Gpu, tex: *c.SDL_GPUTexture) void {
        c.SDL_ReleaseGPUTexture(self.ptr, tex);
    }
    pub fn releaseSampler(self: *Gpu, sampler: *c.SDL_GPUSampler) void {
        c.SDL_ReleaseGPUSampler(self.ptr, sampler);
    }
    pub fn releaseShader(self: *Gpu, shader: *c.SDL_GPUShader) void {
        c.SDL_ReleaseGPUShader(self.ptr, shader);
    }
    pub fn releaseGraphicsPipeline(self: *Gpu, pipeline: *c.SDL_GPUGraphicsPipeline) void {
        c.SDL_ReleaseGPUGraphicsPipeline(self.ptr, pipeline);
    }

    // ---------------- transfer buffer 映射 ----------------

    pub fn mapTransferBuffer(self: *Gpu, tb: *c.SDL_GPUTransferBuffer) ?*anyopaque {
        return c.SDL_MapGPUTransferBuffer(self.ptr, tb, true);
    }
    pub fn unmapTransferBuffer(self: *Gpu, tb: *c.SDL_GPUTransferBuffer) void {
        c.SDL_UnmapGPUTransferBuffer(self.ptr, tb);
    }

    // ---------------- 帧 ----------------

    /// 一帧的上下文: command buffer + swapchain 纹理.
    pub const Frame = struct {
        cmd: *c.SDL_GPUCommandBuffer,
        swapchain: *c.SDL_GPUTexture,
        width: u32,
        height: u32,
    };

    /// 取 command buffer 并等待 swapchain(vsync 阻塞).
    /// 窗口最小化等拿不到 swapchain 时返回 null, 调用方跳过本帧.
    pub fn beginFrame(self: *Gpu, win: *window.Window) ?Frame {
        const cmd = c.SDL_AcquireGPUCommandBuffer(self.ptr) orelse return null;
        var tex: ?*c.SDL_GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, win.ptr, &tex, &w, &h)) {
            _ = c.SDL_SubmitGPUCommandBuffer(cmd);
            return null;
        }
        return .{ .cmd = cmd, .swapchain = tex.?, .width = w, .height = h };
    }

    pub fn submit(self: *Gpu, cmd: *c.SDL_GPUCommandBuffer) void {
        _ = self;
        _ = c.SDL_SubmitGPUCommandBuffer(cmd);
    }

    // ---------------- command buffer / pass ----------------

    pub const Cmd = struct {
        ptr: *c.SDL_GPUCommandBuffer,

        pub fn beginCopyPass(self: Cmd) ?CopyPass {
            return .{ .ptr = c.SDL_BeginGPUCopyPass(self.ptr) orelse return null };
        }

        /// 单颜色目标 + 可选深度目标的 render pass(多目标/高级 pass 直接调 c.SDL_BeginGPURenderPass2).
        pub fn beginRenderPass(
            self: Cmd,
            color_targets: []const c.SDL_GPUColorTargetInfo,
            depth_target: ?*const c.SDL_GPUDepthStencilTargetInfo,
        ) ?RenderPass {
            const depth: [*c]const c.SDL_GPUDepthStencilTargetInfo = if (depth_target) |d| d else null;
            const ptr = c.SDL_BeginGPURenderPass(self.ptr, color_targets.ptr, @intCast(color_targets.len), depth) orelse return null;
            return .{ .ptr = ptr };
        }

        /// uniform 推送(注意: SDL3 的 uniform 挂在 command buffer 上, 不是 render pass).
        pub fn pushVertexUniformData(self: Cmd, slot: u32, data: []const u8) void {
            c.SDL_PushGPUVertexUniformData(self.ptr, slot, data.ptr, @intCast(data.len));
        }
    };

    /// copy pass: 帧首集中上传(顶点/索引/纹理像素), 见 Part A §6.3 ①.
    pub const CopyPass = struct {
        ptr: *c.SDL_GPUCopyPass,

        /// 上传纹理像素; 目标纹理携带在 region.texture 里(SDL 的调用约定)。
        pub fn uploadToTexture(
            self: CopyPass,
            transfer_buffer: *c.SDL_GPUTransferBuffer,
            offset: u32,
            region: c.SDL_GPUTextureRegion,
        ) void {
            const source = c.SDL_GPUTextureTransferInfo{
                .transfer_buffer = transfer_buffer,
                .offset = offset,
                .pixels_per_row = region.w,
                .rows_per_layer = region.h,
            };
            c.SDL_UploadToGPUTexture(self.ptr, &source, &region, false);
        }

        pub fn uploadToBuffer(
            self: CopyPass,
            transfer_buffer: *c.SDL_GPUTransferBuffer,
            offset: u32,
            buffer: *c.SDL_GPUBuffer,
            dst_offset: u32,
            size: u32,
        ) void {
            const source = c.SDL_GPUTransferBufferLocation{
                .transfer_buffer = transfer_buffer,
                .offset = offset,
            };
            const dest = c.SDL_GPUBufferRegion{
                .buffer = buffer,
                .offset = dst_offset,
                .size = size,
            };
            c.SDL_UploadToGPUBuffer(self.ptr, &source, &dest, false);
        }

        pub fn end(self: CopyPass) void {
            c.SDL_EndGPUCopyPass(self.ptr);
        }
    };

    /// render pass: 绑定管线/顶点/索引/采样器后绘制.
    pub const RenderPass = struct {
        ptr: *c.SDL_GPURenderPass,

        pub fn bindPipeline(self: RenderPass, pipeline: *c.SDL_GPUGraphicsPipeline) void {
            c.SDL_BindGPUGraphicsPipeline(self.ptr, pipeline);
        }
        pub fn bindVertexBuffers(self: RenderPass, first_slot: u32, bindings: []const c.SDL_GPUBufferBinding) void {
            c.SDL_BindGPUVertexBuffers(self.ptr, first_slot, bindings.ptr, @intCast(bindings.len));
        }
        pub fn bindIndexBuffer(self: RenderPass, binding: c.SDL_GPUBufferBinding, element_size: c.SDL_GPUIndexElementSize) void {
            c.SDL_BindGPUIndexBuffer(self.ptr, &binding, element_size);
        }
        pub fn bindFragmentSamplers(self: RenderPass, first_slot: u32, bindings: []const c.SDL_GPUTextureSamplerBinding) void {
            c.SDL_BindGPUFragmentSamplers(self.ptr, first_slot, bindings.ptr, @intCast(bindings.len));
        }
        pub fn drawPrimitives(self: RenderPass, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void {
            c.SDL_DrawGPUPrimitives(self.ptr, vertex_count, instance_count, first_vertex, first_instance);
        }
        pub fn drawIndexedPrimitives(self: RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
            c.SDL_DrawGPUIndexedPrimitives(self.ptr, index_count, instance_count, first_index, vertex_offset, first_instance);
        }
        pub fn setScissor(self: RenderPass, rect: c.SDL_Rect) void {
            c.SDL_SetGPUScissor(self.ptr, &rect);
        }
        pub fn setViewport(self: RenderPass, viewport: c.SDL_GPUViewport) void {
            c.SDL_SetGPUViewport(self.ptr, &viewport);
        }
        pub fn end(self: RenderPass) void {
            c.SDL_EndGPURenderPass(self.ptr);
        }
    };
};

/// 清屏 render pass(最小闭环验证用: 设备 → command buffer → swapchain → pass → submit).
pub fn clearPass(cmd: *c.SDL_GPUCommandBuffer, swapchain: *c.SDL_GPUTexture, color: c.SDL_FColor) void {
    var target: c.SDL_GPUColorTargetInfo = .{
        .texture = swapchain,
        .clear_color = color,
        .load_op = @intCast(c.SDL_GPU_LOADOP_CLEAR),
        .store_op = @intCast(c.SDL_GPU_STOREOP_STORE),
    };
    const pass = c.SDL_BeginGPURenderPass(cmd, &target, 1, null) orelse return;
    c.SDL_EndGPURenderPass(pass);
}
