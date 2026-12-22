//! RHI 契约(../rhi.zig)的 SDL_GPU 实现: 句柄池映射到 SDL_GPU 对象(防 ABA)。
//! 依赖: bindings.zig(原始绑定)与 gpu.zig(SDL_GPU 薄封装, 全部 SDL 结构体组装在那边)。
//! 本文件职责: 枚举映射 + 句柄池 + 契约签名。

const std = @import("std");
const c = @import("bindings.zig");
const gpu = @import("gpu.zig");
const win = @import("window.zig");
const rhi = @import("generic").rhi;

pub const Error = gpu.Error || error{InvalidHandle};

const POOL_MAX = 256;
const MAX_TARGETS = 8; // SDL 便携下限; 实际以设备支持为准(见 Part E 能力门控)
const MAX_VERTEX_BUFFERS = 8;
const MAX_VERTEX_ATTRIBUTES = 16;
const MAX_WAIT_FENCES = 8;

/// 固定容量句柄池: index 0 恒空(= Handle.invalid), release 后 generation+1。
/// 生产实现应改动态扩容(见 design.md Part A §6.4 TexturePool), 演示用固定容量。
fn Pool(comptime T: type, comptime H: type) type {
    return struct {
        ptrs: [POOL_MAX]?*T = @splat(null),
        gens: [POOL_MAX]u32 = @splat(0),

        fn add(self: *@This(), p: *T) H {
            // index 0 恒空(= Handle.invalid), 实际对象从 1 号槽开始分配。
            for (1..POOL_MAX) |i| {
                if (self.ptrs[i] == null) {
                    self.ptrs[i] = p;
                    return .{ .index = @intCast(i), .generation = self.gens[i] };
                }
            }
            unreachable; // 池满
        }
        fn get(self: *const @This(), id: H) ?*T {
            if (id.index == 0 or id.index >= POOL_MAX) return null;
            if (self.gens[id.index] != id.generation) return null;
            return self.ptrs[id.index];
        }
        fn remove(self: *@This(), id: H) ?*T {
            const p = self.get(id) orelse return null;
            self.ptrs[id.index] = null;
            self.gens[id.index] +%= 1;
            return p;
        }
    };
}

pub const Rhi = struct {
    device: gpu.Gpu,
    textures: Pool(c.SDL_GPUTexture, rhi.TextureId) = .{},
    buffers: Pool(c.SDL_GPUBuffer, rhi.BufferId) = .{},
    transfers: Pool(c.SDL_GPUTransferBuffer, rhi.TransferBufferId) = .{},
    transfer_sizes: [POOL_MAX]u32 = @splat(0),
    samplers: Pool(c.SDL_GPUSampler, rhi.SamplerId) = .{},
    shaders: Pool(c.SDL_GPUShader, rhi.ShaderId) = .{},
    pipelines: Pool(c.SDL_GPUGraphicsPipeline, rhi.PipelineId) = .{},
    fences: Pool(c.SDL_GPUFence, rhi.Fence) = .{},

    // ---- 设备生命周期与能力 ----
    pub fn create(debug: bool) Error!Rhi {
        return .{ .device = try gpu.Gpu.create(debug) };
    }
    pub fn destroy(self: *Rhi) void {
        self.device.destroy();
    }
    pub fn driver(self: *Rhi) []const u8 {
        return self.device.driver();
    }
    pub fn getCapabilities(self: *Rhi) rhi.Capabilities {
        // SDL_GPU 的事实能力面(见 ../rhi.zig 契约注释): 除 backend_name 外全部为 false 默认,
        // 与 SDL 3.4.22 绑定核实一致 —— 显式 barrier/多队列/bind group 等为"内建/不存在"。
        const driver_name = self.device.driver();
        // 着色器格式按驱动选: D3D12/D3D11 → DXIL, Vulkan → SPIRV, Metal 及其它 → MSL。
        const fmt: rhi.ShaderFormat = if (std.mem.startsWith(u8, driver_name, "direct3d"))
            .dxil
        else if (std.mem.eql(u8, driver_name, "vulkan"))
            .spirv
        else
            .msl;
        return .{ .backend_name = driver_name, .preferred_shader_format = fmt };
    }
    pub fn claimWindow(self: *Rhi, w: *win.Window) Error!void {
        try self.device.claimWindow(w);
    }

    // ---- 呈现 ----
    pub fn setSwapchainParameters(self: *Rhi, w: *win.Window, params: rhi.SwapchainParameters) bool {
        return self.device.setSwapchainParameters(w, toSdlComposition(params.composition), toSdlPresentMode(params.present_mode));
    }
    pub fn supportsPresentMode(self: *Rhi, w: *win.Window, mode: rhi.PresentMode) bool {
        return self.device.supportsPresentMode(w, toSdlPresentMode(mode));
    }

    // ---- 同步(Fence 是唯一 CPU-GPU 同步点) ----
    pub fn waitIdle(self: *Rhi) void {
        self.device.waitIdle();
    }
    pub fn submitFenced(self: *Rhi, cmd: Cmd) ?rhi.Fence {
        const f = self.device.submitFenced(cmd.ptr) orelse return null;
        return self.fences.add(f);
    }
    pub fn waitFences(self: *Rhi, wait_all: bool, fences: []const rhi.Fence) bool {
        var sdl_fences: [MAX_WAIT_FENCES]?*c.SDL_GPUFence = @splat(null);
        if (fences.len > sdl_fences.len) return false;
        for (fences, 0..) |f, i| {
            sdl_fences[i] = self.fences.get(f);
        }
        return self.device.waitFences(wait_all, sdl_fences[0..fences.len]);
    }
    pub fn releaseFence(self: *Rhi, fence: rhi.Fence) void {
        if (self.fences.remove(fence)) |f| self.device.releaseFence(f);
    }

    // ---- 帧(仅 UI 线程, 见 design.md Part A §2.2) ----
    pub fn beginFrame(self: *Rhi, w: *win.Window) ?Frame {
        const f = self.device.beginFrame(w) orelse return null;
        return .{
            .cmd = .{ .ptr = f.cmd, .owner = self, .swapchain = f.swapchain },
            .width = f.width,
            .height = f.height,
        };
    }
    pub fn submit(self: *Rhi, cmd: Cmd) void {
        self.device.submit(cmd.ptr);
    }

    /// 交换链纹理格式(管线的 target_format 必须与之一致; SDR 默认 B8G8R8A8_UNORM)。
    pub fn swapchainFormat(self: *Rhi, w: *win.Window) rhi.TextureFormat {
        const f = c.SDL_GetGPUSwapchainTextureFormat(self.device.ptr, w.ptr);
        if (f == c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM) return .r8g8b8a8_unorm;
        return .b8g8r8a8_unorm;
    }

    // ---- 资源创建 ----
    pub fn createTexture(self: *Rhi, desc: rhi.TextureDesc) Error!rhi.TextureId {
        const tex = try self.device.createTexture(toSdlFormat(desc.format), toSdlUsage(desc.usage), desc.width, desc.height, toSdlSamples(desc.sample_count));
        return self.textures.add(tex);
    }
    pub fn createBuffer(self: *Rhi, usage: rhi.BufferUsage, size: u32) Error!rhi.BufferId {
        const b = try self.device.createBuffer(toSdlBufferUsage(usage), size);
        return self.buffers.add(b);
    }
    pub fn createTransferBuffer(self: *Rhi, size: u32) Error!rhi.TransferBufferId {
        const tb = try self.device.createTransferBuffer(size);
        const id = self.transfers.add(tb);
        self.transfer_sizes[id.index] = size;
        return id;
    }
    pub fn createSampler(self: *Rhi, desc: rhi.SamplerDescriptor) Error!rhi.SamplerId {
        const s = try self.device.createSampler(.{
            .min_filter = toSdlFilter(desc.min_filter),
            .mag_filter = toSdlFilter(desc.mag_filter),
            .mipmap_mode = toSdlMipFilter(desc.mip_filter),
            .address_mode_u = toSdlAddress(desc.address_u),
            .address_mode_v = toSdlAddress(desc.address_v),
            .address_mode_w = toSdlAddress(desc.address_w),
            .mip_lod_bias = desc.mip_lod_bias,
            .min_lod = desc.min_lod,
            .max_lod = desc.max_lod,
            .max_anisotropy = desc.max_anisotropy,
            .enable_anisotropy = desc.enable_anisotropy,
            .enable_compare = desc.enable_compare,
            .compare_op = toSdlCompareOp(desc.compare_op),
        });
        return self.samplers.add(s);
    }
    pub fn createShader(self: *Rhi, binary: rhi.ShaderBinary) Error!rhi.ShaderId {
        // 片段着色器采样 1 张纹理; 顶点/片段均不使用 uniform buffer(顶点位置 CPU 侧转 NDC)。
        const num_samplers: u32 = if (binary.stage == .fragment) 1 else 0;
        const s = try self.device.createShader(toSdlStage(binary.stage), toSdlShaderFormat(binary.format), binary.entrypoint, binary.code, num_samplers, 0);
        return self.shaders.add(s);
    }
    pub fn createPipeline(self: *Rhi, desc: rhi.PipelineDescriptor) Error!rhi.PipelineId {
        const vs = self.shaders.get(desc.vertex_shader) orelse return error.InvalidHandle;
        const fs = self.shaders.get(desc.fragment_shader) orelse return error.InvalidHandle;

        var vbufs: [MAX_VERTEX_BUFFERS]c.SDL_GPUVertexBufferDescription = undefined;
        if (desc.vertex_input.buffers.len > vbufs.len) return error.InvalidHandle;
        for (desc.vertex_input.buffers, 0..) |b, i| {
            vbufs[i] = .{
                .slot = b.binding,
                .pitch = b.stride,
                .input_rate = toSdlInputRate(b.rate),
                .instance_step_rate = b.instance_step_rate,
            };
        }
        var attrs: [MAX_VERTEX_ATTRIBUTES]c.SDL_GPUVertexAttribute = undefined;
        if (desc.vertex_input.attributes.len > attrs.len) return error.InvalidHandle;
        for (desc.vertex_input.attributes, 0..) |a, i| {
            attrs[i] = .{
                .location = a.location,
                .buffer_slot = a.binding,
                .format = toSdlVertexFormat(a.format),
                .offset = a.offset,
            };
        }

        const p = try self.device.createGraphicsPipeline(vs, fs, toSdlFormat(desc.target_format), .{
            .blend = desc.blend.enable,
            .color_write_mask = @intCast(@intFromEnum(desc.blend.write_mask)),
            .src_color_blendfactor = toSdlBlendFactor(desc.blend.color.src),
            .dst_color_blendfactor = toSdlBlendFactor(desc.blend.color.dst),
            .color_blend_op = toSdlBlendOp(desc.blend.color.op),
            .src_alpha_blendfactor = toSdlBlendFactor(desc.blend.alpha.src),
            .dst_alpha_blendfactor = toSdlBlendFactor(desc.blend.alpha.dst),
            .alpha_blend_op = toSdlBlendOp(desc.blend.alpha.op),
            .depth_test = desc.depth_stencil.depth_test,
            .depth_write = desc.depth_stencil.depth_write,
            .depth_compare = toSdlCompareOp(desc.depth_stencil.compare),
            .depth_format = toSdlFormat(desc.depth_format),
            .stencil_test = desc.depth_stencil.stencil_test,
            .stencil_front = toSdlStencilFace(desc.depth_stencil.front),
            .stencil_back = toSdlStencilFace(desc.depth_stencil.back),
            .stencil_compare_mask = desc.depth_stencil.front.compare_mask,
            .stencil_write_mask = desc.depth_stencil.front.write_mask,
            .sample_count = toSdlSamples(desc.multisample.sample_count),
            .sample_mask = desc.multisample.sample_mask,
            .enable_sample_mask = desc.multisample.enable_mask,
            .alpha_to_coverage = desc.multisample.alpha_to_coverage,
            .topology = toSdlTopology(desc.topology),
            .fill_mode = toSdlFillMode(desc.rasterizer.fill),
            .cull_mode = toSdlCullMode(desc.rasterizer.cull),
            .front_face = toSdlFrontFace(desc.rasterizer.front_face),
            .depth_bias_enable = desc.rasterizer.depth_bias_enable,
            .depth_bias_constant = desc.rasterizer.depth_bias_constant,
            .depth_bias_clamp = desc.rasterizer.depth_bias_clamp,
            .depth_bias_slope = desc.rasterizer.depth_bias_slope,
            .enable_depth_clip = desc.rasterizer.depth_clip,
            .vertex_buffer_descriptions = vbufs[0..desc.vertex_input.buffers.len],
            .vertex_attributes = attrs[0..desc.vertex_input.attributes.len],
        });
        return self.pipelines.add(p);
    }

    // ---- transfer 映射(单帧内有效, 提交前 unmap) ----
    pub fn mapTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) ?[]u8 {
        const tb = self.transfers.get(id) orelse return null;
        const p = self.device.mapTransferBuffer(tb) orelse return null;
        return @as([*]u8, @ptrCast(p))[0..self.transfer_sizes[id.index]];
    }
    pub fn unmapTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) void {
        if (self.transfers.get(id)) |tb| self.device.unmapTransferBuffer(tb);
    }

    // ---- 释放(generation+1, 旧 id 即失效) ----
    pub fn releaseTexture(self: *Rhi, id: rhi.TextureId) void {
        if (self.textures.remove(id)) |tex| self.device.releaseTexture(tex);
    }
    pub fn releaseBuffer(self: *Rhi, id: rhi.BufferId) void {
        if (self.buffers.remove(id)) |b| self.device.releaseBuffer(b);
    }
    pub fn releaseTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) void {
        if (self.transfers.remove(id)) |tb| self.device.releaseTransferBuffer(tb);
    }
    pub fn releaseSampler(self: *Rhi, id: rhi.SamplerId) void {
        if (self.samplers.remove(id)) |s| self.device.releaseSampler(s);
    }
    pub fn releaseShader(self: *Rhi, id: rhi.ShaderId) void {
        if (self.shaders.remove(id)) |s| self.device.releaseShader(s);
    }
    pub fn releasePipeline(self: *Rhi, id: rhi.PipelineId) void {
        if (self.pipelines.remove(id)) |p| self.device.releaseGraphicsPipeline(p);
    }
};

pub const Frame = struct {
    cmd: Cmd,
    width: u32,
    height: u32,
};

pub const Cmd = struct {
    ptr: *c.SDL_GPUCommandBuffer,
    owner: *Rhi,
    swapchain: *c.SDL_GPUTexture, // ColorTarget.swapchain 的目标

    pub fn beginCopyPass(self: Cmd) ?CopyPass {
        const gcmd = gpu.Gpu.Cmd{ .ptr = self.ptr };
        const pass = gcmd.beginCopyPass() orelse return null;
        return .{ .ptr = pass.ptr, .owner = self.owner };
    }

    /// 颜色目标渲染 pass(v1 不含深度目标, 见 ../rhi.zig 契约注释)。
    pub fn beginRenderPass(self: Cmd, targets: []const rhi.ColorTarget) ?RenderPass {
        var infos: [MAX_TARGETS]c.SDL_GPUColorTargetInfo = undefined;
        if (targets.len > infos.len) return null;
        for (targets, 0..) |t, i| {
            infos[i] = switch (t) {
                .swapchain => |s| c.SDL_GPUColorTargetInfo{
                    .texture = self.swapchain,
                    .clear_color = toFColor(s.clear),
                    .load_op = toSdlLoadOp(s.load),
                    .store_op = toSdlStoreOp(s.store),
                },
                .texture => |tt| blk: {
                    const tex = self.owner.textures.get(tt.id) orelse return null;
                    break :blk c.SDL_GPUColorTargetInfo{
                        .texture = tex,
                        .clear_color = toFColor(tt.clear),
                        .load_op = toSdlLoadOp(tt.load),
                        .store_op = toSdlStoreOp(tt.store),
                    };
                },
            };
        }
        const gcmd = gpu.Gpu.Cmd{ .ptr = self.ptr };
        const pass = gcmd.beginRenderPass(infos[0..targets.len], null) orelse return null;
        return .{ .ptr = pass.ptr, .owner = self.owner };
    }

    /// uniform 推送(注意: SDL3 的 uniform 挂在 command buffer 上, 不是 render pass)。
    pub fn pushVertexUniformData(self: Cmd, slot: u32, data: []const u8) void {
        c.SDL_PushGPUVertexUniformData(self.ptr, slot, data.ptr, @intCast(data.len));
    }
};

pub const CopyPass = struct {
    ptr: *c.SDL_GPUCopyPass,
    owner: *Rhi,

    pub fn uploadToTexture(self: CopyPass, src: rhi.TransferBufferId, offset: u32, dst: rhi.TextureId, region: rhi.TextureRegion) void {
        const tb = self.owner.transfers.get(src) orelse return;
        const tex = self.owner.textures.get(dst) orelse return;
        const gpass = gpu.Gpu.CopyPass{ .ptr = self.ptr };
        gpass.uploadToTexture(tb, offset, .{
            .texture = tex,
            .mip_level = region.mip_level,
            .layer = region.layer,
            .x = region.x,
            .y = region.y,
            .z = 0,
            .w = region.w,
            .h = region.h,
            .d = 1,
        });
    }

    pub fn uploadToBuffer(self: CopyPass, src: rhi.TransferBufferId, offset: u32, dst: rhi.BufferId, dst_offset: u32, size: u32) void {
        const tb = self.owner.transfers.get(src) orelse return;
        const buf = self.owner.buffers.get(dst) orelse return;
        const gpass = gpu.Gpu.CopyPass{ .ptr = self.ptr };
        gpass.uploadToBuffer(tb, offset, buf, dst_offset, size);
    }

    pub fn end(self: CopyPass) void {
        (gpu.Gpu.CopyPass{ .ptr = self.ptr }).end();
    }
};

pub const RenderPass = struct {
    ptr: *c.SDL_GPURenderPass,
    owner: *Rhi,

    pub fn bindPipeline(self: RenderPass, id: rhi.PipelineId) void {
        const p = self.owner.pipelines.get(id) orelse return;
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).bindPipeline(p);
    }
    pub fn bindVertexBuffers(self: RenderPass, first_slot: u32, bindings: []const rhi.BufferBinding) void {
        var sdl_bindings: [8]c.SDL_GPUBufferBinding = undefined;
        if (bindings.len > sdl_bindings.len) return;
        for (bindings, 0..) |b, i| {
            sdl_bindings[i] = .{ .buffer = self.owner.buffers.get(b.buffer), .offset = b.offset };
        }
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).bindVertexBuffers(first_slot, sdl_bindings[0..bindings.len]);
    }
    pub fn bindIndexBuffer(self: RenderPass, binding: rhi.BufferBinding, element_size: rhi.IndexElementSize) void {
        const sdl_binding = c.SDL_GPUBufferBinding{ .buffer = self.owner.buffers.get(binding.buffer), .offset = binding.offset };
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).bindIndexBuffer(sdl_binding, toSdlIndexSize(element_size));
    }
    pub fn bindFragmentSamplers(self: RenderPass, first_slot: u32, bindings: []const rhi.TextureSamplerBinding) void {
        var sdl_bindings: [8]c.SDL_GPUTextureSamplerBinding = undefined;
        if (bindings.len > sdl_bindings.len) return;
        for (bindings, 0..) |b, i| {
            sdl_bindings[i] = .{ .texture = self.owner.textures.get(b.texture), .sampler = self.owner.samplers.get(b.sampler) };
        }
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).bindFragmentSamplers(first_slot, sdl_bindings[0..bindings.len]);
    }
    pub fn drawPrimitives(self: RenderPass, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void {
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).drawPrimitives(vertex_count, instance_count, first_vertex, first_instance);
    }
    pub fn drawIndexedPrimitives(self: RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).drawIndexedPrimitives(index_count, instance_count, first_index, vertex_offset, first_instance);
    }
    pub fn setScissor(self: RenderPass, rect: rhi.Rect) void {
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).setScissor(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
    }
    pub fn setViewport(self: RenderPass, vp: rhi.Viewport) void {
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).setViewport(.{ .x = vp.x, .y = vp.y, .w = vp.w, .h = vp.h, .min_depth = vp.min_depth, .max_depth = vp.max_depth });
    }
    pub fn end(self: RenderPass) void {
        (gpu.Gpu.RenderPass{ .ptr = self.ptr }).end();
    }
};

// ============================ 枚举映射(generic → SDL_GPU) ============================

fn toSdlFormat(f: rhi.TextureFormat) c.SDL_GPUTextureFormat {
    return switch (f) {
        .invalid => @intCast(c.SDL_GPU_TEXTUREFORMAT_INVALID),
        .a8_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_A8_UNORM),
        .b4g4r4a4_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_B4G4R4A4_UNORM),
        .b5g5r5a1_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_B5G5R5A1_UNORM),
        .b5g6r5_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_B5G6R5_UNORM),
        .b8g8r8a8_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM),
        .b8g8r8a8_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB),
        .r8_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8_UNORM),
        .r8_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8_SNORM),
        .r8_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8_UINT),
        .r8_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8_INT),
        .r8g8_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8_UNORM),
        .r8g8_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8_SNORM),
        .r8g8_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8_UINT),
        .r8g8_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8_INT),
        .r8g8b8a8_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM),
        .r8g8b8a8_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB),
        .r8g8b8a8_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_SNORM),
        .r8g8b8a8_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UINT),
        .r8g8b8a8_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_INT),
        .r16_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16_UNORM),
        .r16_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16_SNORM),
        .r16_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16_UINT),
        .r16_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16_INT),
        .r16_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16_FLOAT),
        .r16g16_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16_UNORM),
        .r16g16_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16_SNORM),
        .r16g16_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16_UINT),
        .r16g16_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16_INT),
        .r16g16_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16_FLOAT),
        .r16g16b16a16_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_UNORM),
        .r16g16b16a16_snorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_SNORM),
        .r16g16b16a16_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_UINT),
        .r16g16b16a16_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_INT),
        .r16g16b16a16_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT),
        .r32_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32_UINT),
        .r32_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32_INT),
        .r32_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32_FLOAT),
        .r32g32_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32_UINT),
        .r32g32_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32_INT),
        .r32g32_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32_FLOAT),
        .r32g32b32a32_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32B32A32_UINT),
        .r32g32b32a32_int => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32B32A32_INT),
        .r32g32b32a32_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_R32G32B32A32_FLOAT),
        .r10g10b10a2_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_R10G10B10A2_UNORM),
        .r11g11b10_ufloat => @intCast(c.SDL_GPU_TEXTUREFORMAT_R11G11B10_UFLOAT),
        .d16_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_D16_UNORM),
        .d24_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_D24_UNORM),
        .d24_unorm_s8_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_D24_UNORM_S8_UINT),
        .d32_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_D32_FLOAT),
        .d32_float_s8_uint => @intCast(c.SDL_GPU_TEXTUREFORMAT_D32_FLOAT_S8_UINT),
        .bc1_rgba_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC1_RGBA_UNORM),
        .bc1_rgba_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC1_RGBA_UNORM_SRGB),
        .bc2_rgba_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC2_RGBA_UNORM),
        .bc2_rgba_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC2_RGBA_UNORM_SRGB),
        .bc3_rgba_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC3_RGBA_UNORM),
        .bc3_rgba_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC3_RGBA_UNORM_SRGB),
        .bc4_r_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC4_R_UNORM),
        .bc5_rg_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC5_RG_UNORM),
        .bc6h_rgb_float => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC6H_RGB_FLOAT),
        .bc6h_rgb_ufloat => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC6H_RGB_UFLOAT),
        .bc7_rgba_unorm => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC7_RGBA_UNORM),
        .bc7_rgba_unorm_srgb => @intCast(c.SDL_GPU_TEXTUREFORMAT_BC7_RGBA_UNORM_SRGB),
        // ASTC 预留: 需要时补 ASTC_4x4..12x12_UNORM 映射
        _ => @intCast(c.SDL_GPU_TEXTUREFORMAT_INVALID),
    };
}

fn toSdlVertexFormat(f: rhi.VertexFormat) c.SDL_GPUVertexElementFormat {
    return switch (f) {
        .uint => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UINT),
        .uint2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UINT2),
        .uint3 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UINT3),
        .uint4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UINT4),
        .int => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_INT),
        .int2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_INT2),
        .int3 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_INT3),
        .int4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_INT4),
        .float => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT),
        .float2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2),
        .float3 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3),
        .float4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4),
        .half2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_HALF2),
        .half4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_HALF4),
        .ubyte2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE2),
        .ubyte2_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE2_NORM),
        .ubyte4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4),
        .ubyte4_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM),
        .byte2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_BYTE2),
        .byte2_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_BYTE2_NORM),
        .byte4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_BYTE4),
        .byte4_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_BYTE4_NORM),
        .ushort2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_USHORT2),
        .ushort2_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_USHORT2_NORM),
        .ushort4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4),
        .ushort4_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4_NORM),
        .short2 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_SHORT2),
        .short2_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_SHORT2_NORM),
        .short4 => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_SHORT4),
        .short4_norm => @intCast(c.SDL_GPU_VERTEXELEMENTFORMAT_SHORT4_NORM),
    };
}

fn toSdlUsage(u: rhi.TextureUsage) c.SDL_GPUTextureUsageFlags {
    const bits = @intFromEnum(u);
    var flags: c.SDL_GPUTextureUsageFlags = 0;
    if (bits & @intFromEnum(rhi.TextureUsage.sampler) != 0) flags |= c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    if (bits & @intFromEnum(rhi.TextureUsage.color_target) != 0) flags |= c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET;
    return flags;
}
fn toSdlBufferUsage(u: rhi.BufferUsage) c.SDL_GPUBufferUsageFlags {
    const bits = @intFromEnum(u);
    var flags: c.SDL_GPUBufferUsageFlags = 0;
    if (bits & @intFromEnum(rhi.BufferUsage.vertex) != 0) flags |= c.SDL_GPU_BUFFERUSAGE_VERTEX;
    if (bits & @intFromEnum(rhi.BufferUsage.index) != 0) flags |= c.SDL_GPU_BUFFERUSAGE_INDEX;
    return flags;
}
fn toSdlSamples(s: rhi.SampleCount) c.SDL_GPUSampleCount {
    // 注意: SDL_GPU_SAMPLECOUNT_1 = 0, 不能直接 @intCast(枚举值 1) 否则变成 2x MSAA。
    return switch (s) {
        .count_1 => @intCast(c.SDL_GPU_SAMPLECOUNT_1),
        .count_2 => @intCast(c.SDL_GPU_SAMPLECOUNT_2),
        .count_4 => @intCast(c.SDL_GPU_SAMPLECOUNT_4),
        .count_8 => @intCast(c.SDL_GPU_SAMPLECOUNT_8),
    };
}
fn toSdlFilter(f: rhi.Filter) c.SDL_GPUFilter {
    return switch (f) {
        .nearest => @intCast(c.SDL_GPU_FILTER_NEAREST),
        .linear => @intCast(c.SDL_GPU_FILTER_LINEAR),
    };
}
fn toSdlMipFilter(f: rhi.Filter) c.SDL_GPUSamplerMipmapMode {
    return switch (f) {
        .nearest => @intCast(c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST),
        .linear => @intCast(c.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR),
    };
}
fn toSdlAddress(a: rhi.AddressMode) c.SDL_GPUSamplerAddressMode {
    return switch (a) {
        .repeat => @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_REPEAT),
        .mirrored_repeat => @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_MIRRORED_REPEAT),
        .clamp_to_edge => @intCast(c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE),
    };
}
fn toSdlCompareOp(op: rhi.CompareOp) c.SDL_GPUCompareOp {
    return switch (op) {
        .never => @intCast(c.SDL_GPU_COMPAREOP_NEVER),
        .less => @intCast(c.SDL_GPU_COMPAREOP_LESS),
        .equal => @intCast(c.SDL_GPU_COMPAREOP_EQUAL),
        .less_equal => @intCast(c.SDL_GPU_COMPAREOP_LESS_OR_EQUAL),
        .greater => @intCast(c.SDL_GPU_COMPAREOP_GREATER),
        .not_equal => @intCast(c.SDL_GPU_COMPAREOP_NOT_EQUAL),
        .greater_equal => @intCast(c.SDL_GPU_COMPAREOP_GREATER_OR_EQUAL),
        .always => @intCast(c.SDL_GPU_COMPAREOP_ALWAYS),
    };
}
fn toSdlStencilOp(op: rhi.StencilOp) c.SDL_GPUStencilOp {
    return switch (op) {
        .keep => @intCast(c.SDL_GPU_STENCILOP_KEEP),
        .zero => @intCast(c.SDL_GPU_STENCILOP_ZERO),
        .replace => @intCast(c.SDL_GPU_STENCILOP_REPLACE),
        .increment_and_clamp => @intCast(c.SDL_GPU_STENCILOP_INCREMENT_AND_CLAMP),
        .decrement_and_clamp => @intCast(c.SDL_GPU_STENCILOP_DECREMENT_AND_CLAMP),
        .invert => @intCast(c.SDL_GPU_STENCILOP_INVERT),
        .increment_and_wrap => @intCast(c.SDL_GPU_STENCILOP_INCREMENT_AND_WRAP),
        .decrement_and_wrap => @intCast(c.SDL_GPU_STENCILOP_DECREMENT_AND_WRAP),
    };
}
fn toSdlStencilFace(face: rhi.StencilFace) c.SDL_GPUStencilOpState {
    return .{
        .fail_op = toSdlStencilOp(face.fail),
        .pass_op = toSdlStencilOp(face.pass),
        .depth_fail_op = toSdlStencilOp(face.depth_fail),
        .compare_op = toSdlCompareOp(face.compare),
    };
}
fn toSdlBlendFactor(f: rhi.BlendFactor) c.SDL_GPUBlendFactor {
    return switch (f) {
        .zero => @intCast(c.SDL_GPU_BLENDFACTOR_ZERO),
        .one => @intCast(c.SDL_GPU_BLENDFACTOR_ONE),
        .src_color => @intCast(c.SDL_GPU_BLENDFACTOR_SRC_COLOR),
        .one_minus_src_color => @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_COLOR),
        .src_alpha => @intCast(c.SDL_GPU_BLENDFACTOR_SRC_ALPHA),
        .one_minus_src_alpha => @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        .dst_color => @intCast(c.SDL_GPU_BLENDFACTOR_DST_COLOR),
        .one_minus_dst_color => @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_COLOR),
        .dst_alpha => @intCast(c.SDL_GPU_BLENDFACTOR_DST_ALPHA),
        .one_minus_dst_alpha => @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_ALPHA),
        .src_alpha_saturate => @intCast(c.SDL_GPU_BLENDFACTOR_SRC_ALPHA_SATURATE),
        .constant_color => @intCast(c.SDL_GPU_BLENDFACTOR_CONSTANT_COLOR),
        .one_minus_constant_color => @intCast(c.SDL_GPU_BLENDFACTOR_ONE_MINUS_CONSTANT_COLOR),
    };
}
fn toSdlBlendOp(op: rhi.BlendOp) c.SDL_GPUBlendOp {
    return switch (op) {
        .add => @intCast(c.SDL_GPU_BLENDOP_ADD),
        .subtract => @intCast(c.SDL_GPU_BLENDOP_SUBTRACT),
        .reverse_subtract => @intCast(c.SDL_GPU_BLENDOP_REVERSE_SUBTRACT),
        .min => @intCast(c.SDL_GPU_BLENDOP_MIN),
        .max => @intCast(c.SDL_GPU_BLENDOP_MAX),
    };
}
fn toSdlTopology(t: rhi.PrimitiveTopology) c.SDL_GPUPrimitiveType {
    return switch (t) {
        .point_list => @intCast(c.SDL_GPU_PRIMITIVETYPE_POINTLIST),
        .line_list => @intCast(c.SDL_GPU_PRIMITIVETYPE_LINELIST),
        .line_strip => @intCast(c.SDL_GPU_PRIMITIVETYPE_LINESTRIP),
        .triangle_list => @intCast(c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST),
        .triangle_strip => @intCast(c.SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP),
    };
}
fn toSdlFillMode(m: rhi.FillMode) c.SDL_GPUFillMode {
    return switch (m) {
        .solid => @intCast(c.SDL_GPU_FILLMODE_FILL),
        .wireframe => @intCast(c.SDL_GPU_FILLMODE_LINE),
    };
}
fn toSdlCullMode(m: rhi.CullMode) c.SDL_GPUCullMode {
    return switch (m) {
        .none => @intCast(c.SDL_GPU_CULLMODE_NONE),
        .front => @intCast(c.SDL_GPU_CULLMODE_FRONT),
        .back => @intCast(c.SDL_GPU_CULLMODE_BACK),
    };
}
fn toSdlFrontFace(f: rhi.FrontFace) c.SDL_GPUFrontFace {
    return switch (f) {
        .counter_clockwise => @intCast(c.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE),
        .clockwise => @intCast(c.SDL_GPU_FRONTFACE_CLOCKWISE),
    };
}
fn toSdlInputRate(r: rhi.VertexInputRate) c.SDL_GPUVertexInputRate {
    return switch (r) {
        .per_vertex => @intCast(c.SDL_GPU_VERTEXINPUTRATE_VERTEX),
        .per_instance => @intCast(c.SDL_GPU_VERTEXINPUTRATE_INSTANCE),
    };
}
fn toSdlStage(s: rhi.ShaderStage) c.SDL_GPUShaderStage {
    return switch (s) {
        .vertex => @intCast(c.SDL_GPU_SHADERSTAGE_VERTEX),
        .fragment => @intCast(c.SDL_GPU_SHADERSTAGE_FRAGMENT),
    };
}
fn toSdlShaderFormat(f: rhi.ShaderFormat) c.SDL_GPUShaderFormat {
    return switch (f) {
        .dxil => c.SDL_GPU_SHADERFORMAT_DXIL,
        .spirv => c.SDL_GPU_SHADERFORMAT_SPIRV,
        .msl => c.SDL_GPU_SHADERFORMAT_MSL,
    };
}
fn toSdlIndexSize(s: rhi.IndexElementSize) c.SDL_GPUIndexElementSize {
    return switch (s) {
        .u16 => @intCast(c.SDL_GPU_INDEXELEMENTSIZE_16BIT),
        .u32 => @intCast(c.SDL_GPU_INDEXELEMENTSIZE_32BIT),
    };
}
fn toSdlLoadOp(l: rhi.LoadOp) c.SDL_GPULoadOp {
    return switch (l) {
        .load => @intCast(c.SDL_GPU_LOADOP_LOAD),
        .clear => @intCast(c.SDL_GPU_LOADOP_CLEAR),
        .dont_care => @intCast(c.SDL_GPU_LOADOP_DONT_CARE),
    };
}
fn toSdlStoreOp(s: rhi.StoreOp) c.SDL_GPUStoreOp {
    return switch (s) {
        .store => @intCast(c.SDL_GPU_STOREOP_STORE),
        .resolve => @intCast(c.SDL_GPU_STOREOP_RESOLVE),
        .resolve_and_store => @intCast(c.SDL_GPU_STOREOP_RESOLVE_AND_STORE),
        .dont_care => @intCast(c.SDL_GPU_STOREOP_DONT_CARE),
    };
}
fn toSdlPresentMode(m: rhi.PresentMode) c.SDL_GPUPresentMode {
    return switch (m) {
        .immediate => @intCast(c.SDL_GPU_PRESENTMODE_IMMEDIATE),
        .mailbox => @intCast(c.SDL_GPU_PRESENTMODE_MAILBOX),
        .vsync => @intCast(c.SDL_GPU_PRESENTMODE_VSYNC),
    };
}
fn toSdlComposition(comp: rhi.SwapchainComposition) c.SDL_GPUSwapchainComposition {
    return switch (comp) {
        .sdr => @intCast(c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR),
        .sdr_linear => @intCast(c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR),
        .hdr_extended_linear => @intCast(c.SDL_GPU_SWAPCHAINCOMPOSITION_HDR_EXTENDED_LINEAR),
        .hdr10_st2084 => @intCast(c.SDL_GPU_SWAPCHAINCOMPOSITION_HDR10_ST2084),
    };
}
fn toFColor(color: rhi.RgbaF) c.SDL_FColor {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}
