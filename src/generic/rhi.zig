//! RHI 接口约定: 句柄 + 操作集 —— **完整单后端 RHI**。
//!
//! 设计蓝本: pictor Rhi.h(五后端可移植 RHI 规范), 按 SDL_GPU 3.4.22 真实能力裁剪:
//!   采纳: 格式/顶点格式全集、采样器描述符、管线状态全集、呈现模式、Fence 同步、能力门控模型
//!   裁剪(不采纳, 理由见各注释): 显式 barrier(SDL_GPU 按 pass 自动同步)、BindGroup/DescriptorSet
//!     (槽位直绑)、多队列(单队列, Copy/Compute 折叠)、时间线信号量(用 Fence)、
//!     RenderPass/Framebuffer 对象(动态渲染内建)、Subpasses、TransientHeap
//!   预留(能力门控, SDL 3.4.22 无): 查询池/DeviceLimits 结构(经 SDL_GetGPUDeviceProperties)、
//!     ClampToBorder 边界色、LogicOp、采样着色、光追、网格着色器
//!
//! 后端契约(实现同名类型, 经 platform.zig 注入):
//!   Rhi:  create(debug) / destroy / driver() []const u8 / getCapabilities() Capabilities /
//!         claimWindow / setSwapchainParameters(window, params) bool /
//!         supportsPresentMode(window, mode) bool /
//!         beginFrame(window) ?Frame / submit(cmd) / submitFenced(cmd) ?Fence /
//!         waitFences(wait_all, fences) bool / releaseFence(fence) / waitIdle() /
//!         create{Texture,Buffer,TransferBuffer,Sampler,Shader,Pipeline} /
//!         mapTransferBuffer / unmapTransferBuffer / release* 系列
//!   Cmd:  beginCopyPass / beginRenderPass(targets) / pushVertexUniformData
//!         (v1 不含深度目标: 2D UI 用不到, 3D 离屏 pass 阶段 5 再补)
//!   CopyPass:   uploadToTexture / uploadToBuffer / end
//!   RenderPass: bindPipeline / bindVertexBuffers / bindIndexBuffer / bindFragmentSamplers
//!               drawPrimitives / drawIndexedPrimitives / setScissor / setViewport / end
//!
//! 泄漏点显式化:
//!   - ShaderBinary.format 是后端相关的(DXIL/SPIRV/MSL), 构建期 shadercross 三产物, 后端只吃自己的 format;
//!   - transfer buffer 的 map 结果仅在当前帧内有效, 提交前必须 unmap;
//!   - Frame/Cmd 只在 UI 线程有效(design.md Part A §2.2), 不跨帧存储。

pub const RgbaF = struct { r: f32 = 0, g: f32 = 0, b: f32 = 0, a: f32 = 1 };

/// 防 ABA 句柄: index 0 恒无效; release 后 generation+1, 旧 id 立即失效(Part A §6.4)。
pub fn Handle(comptime name: []const u8) type {
    _ = name;
    return struct {
        index: u32,
        generation: u32,
        pub const invalid = @This(){ .index = 0, .generation = 0 };
    };
}
pub const TextureId = Handle("Texture");
pub const BufferId = Handle("Buffer");
pub const TransferBufferId = Handle("TransferBuffer");
pub const SamplerId = Handle("Sampler");
pub const ShaderId = Handle("Shader");
pub const PipelineId = Handle("Pipeline");
pub const Fence = Handle("Fence");

// ============================ 纹理格式 ============================

pub const TextureFormat = enum(u32) {
    invalid,
    a8_unorm,
    b4g4r4a4_unorm,
    b5g5r5a1_unorm,
    b5g6r5_unorm,
    b8g8r8a8_unorm,
    b8g8r8a8_unorm_srgb,
    r8_unorm,
    r8_snorm,
    r8_uint,
    r8_int,
    r8g8_unorm,
    r8g8_snorm,
    r8g8_uint,
    r8g8_int,
    r8g8b8a8_unorm,
    r8g8b8a8_unorm_srgb,
    r8g8b8a8_snorm,
    r8g8b8a8_uint,
    r8g8b8a8_int,
    r16_unorm,
    r16_snorm,
    r16_uint,
    r16_int,
    r16_float,
    r16g16_unorm,
    r16g16_snorm,
    r16g16_uint,
    r16g16_int,
    r16g16_float,
    r16g16b16a16_unorm,
    r16g16b16a16_snorm,
    r16g16b16a16_uint,
    r16g16b16a16_int,
    r16g16b16a16_float,
    r32_uint,
    r32_int,
    r32_float,
    r32g32_uint,
    r32g32_int,
    r32g32_float,
    r32g32b32a32_uint,
    r32g32b32a32_int,
    r32g32b32a32_float,
    r10g10b10a2_unorm,
    r11g11b10_ufloat,
    d16_unorm,
    d24_unorm,
    d24_unorm_s8_uint,
    d32_float,
    d32_float_s8_uint,
    bc1_rgba_unorm,
    bc1_rgba_unorm_srgb,
    bc2_rgba_unorm,
    bc2_rgba_unorm_srgb,
    bc3_rgba_unorm,
    bc3_rgba_unorm_srgb,
    bc4_r_unorm,
    bc5_rg_unorm,
    bc6h_rgb_float,
    bc6h_rgb_ufloat,
    bc7_rgba_unorm,
    bc7_rgba_unorm_srgb,
    // ASTC_4x4..12x12 预留: SDL 常量名 ASTC_*x*_UNORM, 按需追加映射
    _,

    pub fn isDepth(f: TextureFormat) bool {
        return switch (f) {
            .d16_unorm, .d24_unorm, .d24_unorm_s8_uint, .d32_float, .d32_float_s8_uint => true,
            else => false,
        };
    }
    pub fn isStencil(f: TextureFormat) bool {
        return f == .d24_unorm_s8_uint or f == .d32_float_s8_uint;
    }
    pub fn isCompressed(f: TextureFormat) bool {
        return @intFromEnum(f) >= @intFromEnum(TextureFormat.bc1_rgba_unorm);
    }
    /// 每像素字节数(压缩格式为块大小的一半近似; 未支持格式返回 0)。
    pub fn blockSize(f: TextureFormat) u32 {
        return switch (f) {
            .r8_unorm, .r8_snorm, .r8_uint, .r8_int, .a8_unorm => 1,
            .r8g8_unorm, .r8g8_snorm, .r8g8_uint, .r8g8_int, .r16_unorm, .r16_snorm, .r16_uint, .r16_int, .r16_float, .d16_unorm, .b5g6r5_unorm, .b4g4r4a4_unorm, .b5g5r5a1_unorm => 2,
            .r8g8b8a8_unorm, .r8g8b8a8_unorm_srgb, .r8g8b8a8_snorm, .r8g8b8a8_uint, .r8g8b8a8_int, .b8g8r8a8_unorm, .b8g8r8a8_unorm_srgb, .r16g16_unorm, .r16g16_snorm, .r16g16_uint, .r16g16_int, .r16g16_float, .r32_uint, .r32_int, .r32_float, .r10g10b10a2_unorm, .r11g11b10_ufloat, .d32_float, .d24_unorm, .d24_unorm_s8_uint, .d32_float_s8_uint => 4,
            .r16g16b16a16_unorm, .r16g16b16a16_snorm, .r16g16b16a16_uint, .r16g16b16a16_int, .r16g16b16a16_float, .r32g32_uint, .r32g32_int, .r32g32_float => 8,
            .r32g32b32a32_uint, .r32g32b32a32_int, .r32g32b32a32_float => 16,
            .bc1_rgba_unorm, .bc1_rgba_unorm_srgb, .bc4_r_unorm => 8,
            .bc2_rgba_unorm, .bc2_rgba_unorm_srgb, .bc3_rgba_unorm, .bc3_rgba_unorm_srgb, .bc5_rg_unorm, .bc6h_rgb_float, .bc6h_rgb_ufloat, .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => 16,
            else => 0,
        };
    }
};

/// 位标志(可组合)。
pub const TextureUsage = enum(u32) {
    sampler = 1 << 0,
    color_target = 1 << 1,
    depth_target = 1 << 2,
    _, // 位掩码: 允许组合值(如 sampler|color_target)
};
pub const BufferUsage = enum(u32) {
    vertex = 1 << 0,
    index = 1 << 1,
    uniform = 1 << 2,
};

pub const SampleCount = enum(u32) { count_1 = 1, count_2 = 2, count_4 = 4, count_8 = 8 };

// ============================ 采样器 ============================

pub const Filter = enum { nearest, linear };
/// SDL 3.4.22 无 ClampToBorder/边界色(能力 Capabilities.sampler_border_color=false, 见契约)。
pub const AddressMode = enum { repeat, mirrored_repeat, clamp_to_edge };

pub const SamplerDescriptor = struct {
    min_filter: Filter = .linear,
    mag_filter: Filter = .linear,
    mip_filter: Filter = .linear,
    address_u: AddressMode = .repeat,
    address_v: AddressMode = .repeat,
    address_w: AddressMode = .repeat,
    mip_lod_bias: f32 = 0,
    min_lod: f32 = 0,
    max_lod: f32 = 1000,
    max_anisotropy: f32 = 1,
    enable_anisotropy: bool = false,
    enable_compare: bool = false,
    compare_op: CompareOp = .always,
};

// ============================ 深度/模板 ============================

pub const CompareOp = enum { never, less, equal, less_equal, greater, not_equal, greater_equal, always };
pub const StencilOp = enum { keep, zero, replace, increment_and_clamp, decrement_and_clamp, invert, increment_and_wrap, decrement_and_wrap };

pub const StencilFace = struct {
    fail: StencilOp = .keep,
    pass: StencilOp = .keep,
    depth_fail: StencilOp = .keep,
    compare: CompareOp = .always,
    compare_mask: u8 = 0xFF,
    write_mask: u8 = 0xFF,
    reference: u8 = 0,
};

pub const DepthStencilState = struct {
    depth_test: bool = false,
    depth_write: bool = false,
    compare: CompareOp = .less,
    stencil_test: bool = false,
    front: StencilFace = .{},
    back: StencilFace = .{},
};

// ============================ 混合 ============================

pub const BlendFactor = enum {
    zero,
    one,
    src_color,
    one_minus_src_color,
    src_alpha,
    one_minus_src_alpha,
    dst_color,
    one_minus_dst_color,
    dst_alpha,
    one_minus_dst_alpha,
    src_alpha_saturate,
    constant_color,
    one_minus_constant_color,
};
pub const BlendOp = enum { add, subtract, reverse_subtract, min, max };
/// LogicOp: SDL_GPU 无(Capabilities.logic_op=false, 预留)。
pub const ColorWriteMask = enum(u8) { none = 0, r = 1, g = 2, b = 4, a = 8, all = 15 };

pub const BlendComponent = struct {
    src: BlendFactor = .one,
    dst: BlendFactor = .zero,
    op: BlendOp = .add,
};

pub const BlendState = struct {
    enable: bool = false,
    color: BlendComponent = .{},
    alpha: BlendComponent = .{},
    write_mask: ColorWriteMask = .all,
};

/// UI 单管线默认: 预乘 alpha 混合(Part A §6.1 Vertex.color 预乘)。
pub const premultipliedAlpha: BlendState = .{
    .enable = true,
    .color = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
    .alpha = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
};

// ============================ 光栅化 ============================

pub const FillMode = enum { solid, wireframe };
pub const CullMode = enum { none, front, back };
pub const FrontFace = enum { counter_clockwise, clockwise };
pub const PrimitiveTopology = enum { point_list, line_list, line_strip, triangle_list, triangle_strip };
// PrimitiveRestart: SDL_GPU 无(预留)。

pub const RasterizerState = struct {
    fill: FillMode = .solid,
    cull: CullMode = .none,
    front_face: FrontFace = .counter_clockwise,
    depth_bias_enable: bool = false,
    depth_bias_constant: f32 = 0,
    depth_bias_clamp: f32 = 0,
    depth_bias_slope: f32 = 0,
    depth_clip: bool = true,
};

pub const MultisampleState = struct {
    sample_count: SampleCount = .count_1,
    sample_mask: u32 = 0,
    enable_mask: bool = false,
    alpha_to_coverage: bool = false,
    // 采样着色(SampleRateShading): SDL_GPU 无(预留)
};

// ============================ 顶点输入 ============================

pub const VertexFormat = enum {
    uint,
    uint2,
    uint3,
    uint4,
    int,
    int2,
    int3,
    int4,
    float,
    float2,
    float3,
    float4,
    half2,
    half4,
    ubyte2,
    ubyte2_norm,
    ubyte4,
    ubyte4_norm,
    byte2,
    byte2_norm,
    byte4,
    byte4_norm,
    ushort2,
    ushort2_norm,
    ushort4,
    ushort4_norm,
    short2,
    short2_norm,
    short4,
    short4_norm,
};

pub const VertexInputRate = enum { per_vertex, per_instance };

pub const VertexBufferLayout = struct {
    binding: u32 = 0,
    stride: u32 = 0,
    rate: VertexInputRate = .per_vertex,
    instance_step_rate: u32 = 0,
};

pub const VertexAttribute = struct {
    location: u32,
    binding: u32 = 0,
    offset: u32 = 0,
    format: VertexFormat,
};

pub const VertexInputState = struct {
    buffers: []const VertexBufferLayout = &.{},
    attributes: []const VertexAttribute = &.{},
};

// ============================ 着色器 ============================

pub const ShaderStage = enum { vertex, fragment };
pub const ShaderFormat = enum { dxil, spirv, msl };

pub const ShaderBinary = struct {
    format: ShaderFormat,
    stage: ShaderStage,
    entrypoint: [:0]const u8,
    code: []const u8, // 构建期 shadercross 产物字节
};

// ============================ 管线 ============================

pub const IndexElementSize = enum { u16, u32 };
pub const LoadOp = enum { load, clear, dont_care };
pub const StoreOp = enum { store, resolve, resolve_and_store, dont_care };

pub const PipelineDescriptor = struct {
    vertex_shader: ShaderId,
    fragment_shader: ShaderId,
    target_format: TextureFormat,
    depth_format: TextureFormat = .d16_unorm,
    vertex_input: VertexInputState = .{},
    topology: PrimitiveTopology = .triangle_list,
    rasterizer: RasterizerState = .{},
    depth_stencil: DepthStencilState = .{},
    blend: BlendState = premultipliedAlpha, // UI 默认
    multisample: MultisampleState = .{},
};

// ============================ 资源描述 ============================

pub const TextureDesc = struct {
    format: TextureFormat,
    usage: TextureUsage,
    width: u32,
    height: u32,
    sample_count: SampleCount = .count_1,
    // 维度/mip/层: v1 仅 2D 单 mip 单层(其余经后端扩展或后续版本)
};

// ============================ 呈现 ============================

/// SDL 3.4.22 实际值域; Fifo/FifoRelaxed 在该版本名为 VSYNC(无 relaxed 档, 预留)。
pub const PresentMode = enum { immediate, mailbox, vsync };
pub const SwapchainComposition = enum { sdr, sdr_linear, hdr_extended_linear, hdr10_st2084 };

pub const SwapchainParameters = struct {
    composition: SwapchainComposition = .sdr,
    present_mode: PresentMode = .mailbox,
};

// ============================ 能力 ============================

/// 后端能力报告(能力门控模型, 蓝本 Rhi.h BackendCapabilities)。
/// 引擎据此选择实现路径; 声明的能力不满足时按"创建失败/命令不生效"契约处理。
pub const Capabilities = struct {
    backend_name: []const u8 = "",
    /// 后端原生着色器格式: D3D12/D3D11 → dxil, Vulkan → spirv, Metal → msl。
    /// 上层据此选 ShaderBinary(DXIL/SPIRV 为构建期 shadercross/dxc 产物, MSL 为源码)。
    preferred_shader_format: ShaderFormat = .msl,
    explicit_barriers: bool = false, // SDL_GPU 按 pass 自动同步
    multiple_queues: bool = false, // 单队列, Copy/Compute 折叠
    bind_groups: bool = false, // 槽位直绑, 无 descriptor set
    timeline_semaphores: bool = false, // 用 Fence
    subpasses: bool = false, // 动态渲染
    logic_op: bool = false,
    sampler_border_color: bool = false,
    queries: bool = false, // SDL 3.4.22 无查询 API
    sample_shading: bool = false,
    ray_tracing: bool = false,
    mesh_shader: bool = false,
    memory_aliasing: bool = false,
};

// DeviceLimits 预留: SDL 3.4.22 无 SDL_GPULimits 结构, 限制经
// SDL_GetGPUDeviceProperties(properties 句柄)查询; 需要时补最小对齐/上限字段。

// ============================ Pass 描述 ============================

/// 颜色目标: swapchain 以变体表达, 渲染器永远拿不到裸纹理指针。
pub const ColorTarget = union(enum) {
    swapchain: struct { clear: RgbaF = .{}, load: LoadOp = .clear, store: StoreOp = .store },
    texture: struct { id: TextureId, clear: RgbaF = .{}, load: LoadOp = .clear, store: StoreOp = .store },
};

pub const TextureRegion = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32,
    h: u32,
    mip_level: u32 = 0,
    layer: u32 = 0,
};

pub const BufferBinding = struct { buffer: BufferId, offset: u32 = 0 };
pub const TextureSamplerBinding = struct { texture: TextureId, sampler: SamplerId };

pub const Rect = struct { x: i32 = 0, y: i32 = 0, w: i32, h: i32 };
pub const Viewport = struct { x: f32 = 0, y: f32 = 0, w: f32, h: f32, min_depth: f32 = 0, max_depth: f32 = 1 };
