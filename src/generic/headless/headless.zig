//! headless 后端(测试): 无 GPU; RHI 记录操作序列供 golden 比对(design.md Part A §10);
//! 事件由测试直接注入; 时钟手动拨动, 保证测试确定性。

const std = @import("std");
const generic = @import("generic");
const event = generic.event;
const time = generic.time;
const rhi = generic.rhi;
const gw = generic.window;

pub const Clock = struct {
    /// 手动拨动的单调纳秒(测试设值后读回)。
    pub var now_ns: u64 = 0;
    pub var tick_ms: u64 = 0;

    pub fn now() time.Instant {
        return .{ .ns = now_ns };
    }
    pub fn ticks() u64 {
        return tick_ms;
    }
};

/// 组合根常用按键(数值与 SDL scancode 表一致, 两个后端共享该约定)。
pub const SCANCODE_ESCAPE: u32 = 41;

/// 平台初始化/退出(headless 无副作用; 与 sdl 后端签名一致)。
pub fn init() !void {}
pub fn quit() void {}
pub fn version() i32 {
    return 0; // 无 SDL 版本号
}

pub const EventPump = struct {
    /// 测试注入队列。
    pub var queue: std.ArrayListUnmanaged(event.InputEvent) = .empty;

    pub fn poll(self: *EventPump, out: *event.InputEvent) bool {
        _ = self;
        if (queue.items.len == 0) return false;
        out.* = queue.orderedRemove(0);
        return true;
    }
};

pub const Window = struct {
    var next_id: u64 = 1;

    window_id: u64 = 0,
    size: gw.Size = .{ .width = 800, .height = 600 },
    scale: f32 = 1.0,
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,

    pub fn create(desc: *const gw.GenericWindow) !Window {
        var self = Window{
            .window_id = next_id,
            .size = .{ .width = desc.size.width, .height = desc.size.height },
        };
        next_id += 1;
        const t = desc.title;
        self.title_len = @min(t.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], t[0..self.title_len]);
        return self;
    }
    pub fn destroy(self: *Window) void {
        _ = self;
    }
    pub fn id(self: *const Window) u64 {
        return self.window_id;
    }
    pub fn sizeInPixels(self: *const Window) gw.Size {
        return self.size;
    }
    pub fn sizeInPoints(self: *const Window) gw.Size {
        return self.size;
    }
    pub fn displayScale(self: *const Window) f32 {
        return self.scale;
    }
    pub fn setTitle(self: *Window, title: [*:0]const u8) void {
        const t = std.mem.span(title);
        self.title_len = @min(t.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], t[0..self.title_len]);
    }
    pub fn getTitle(self: *const Window) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn minimize(self: *Window) void {
        _ = self;
    }
    pub fn maximize(self: *Window) void {
        _ = self;
    }
    pub fn restore(self: *Window) void {
        _ = self;
    }
};

/// 记录的操作: golden 测试按序列字节比对(参考 Part A §10 DrawList golden 思路)。
pub const Op = union(enum) {
    clear: struct { r: f32, g: f32, b: f32, a: f32 },
    draw: struct { pipeline: rhi.PipelineId, vertex_count: u32, instance_count: u32 },
    upload_texture: struct { dst: rhi.TextureId, w: u32, h: u32 },
};

pub const Rhi = struct {
    ops: std.ArrayListUnmanaged(Op) = .empty,
    next_index: u32 = 1,

    pub fn create(debug: bool) !Rhi {
        _ = debug;
        return .{};
    }
    pub fn destroy(self: *Rhi) void {
        self.ops.deinit(std.heap.page_allocator);
    }
    pub fn driver(self: *Rhi) []const u8 {
        _ = self;
        return "headless";
    }
    pub fn claimWindow(self: *Rhi, w: *Window) !void {
        _ = self;
        _ = w;
    }
    pub fn getCapabilities(self: *Rhi) rhi.Capabilities {
        _ = self;
        return .{ .backend_name = "headless" };
    }
    pub fn setSwapchainParameters(self: *Rhi, w: *Window, params: rhi.SwapchainParameters) bool {
        _ = self;
        _ = w;
        _ = params;
        return true;
    }
    pub fn supportsPresentMode(self: *Rhi, w: *Window, mode: rhi.PresentMode) bool {
        _ = self;
        _ = w;
        _ = mode;
        return true;
    }
    pub fn waitIdle(self: *Rhi) void {
        _ = self;
    }
    pub fn submitFenced(self: *Rhi, cmd: Cmd) ?rhi.Fence {
        _ = cmd;
        return self.nextId(rhi.Fence);
    }
    pub fn waitFences(self: *Rhi, wait_all: bool, fences: []const rhi.Fence) bool {
        _ = self;
        _ = wait_all;
        _ = fences;
        return true;
    }
    pub fn releaseFence(self: *Rhi, fence: rhi.Fence) void {
        _ = self;
        _ = fence;
    }
    pub fn beginFrame(self: *Rhi, w: *Window) ?Frame {
        _ = self;
        _ = w;
        return .{ .cmd = .{}, .width = 0, .height = 0 };
    }
    pub fn submit(self: *Rhi, cmd: Cmd) void {
        _ = self;
        _ = cmd;
    }

    fn nextId(self: *Rhi, comptime H: type) H {
        self.next_index += 1;
        return .{ .index = self.next_index - 1, .generation = 0 };
    }
    /// 交换链格式: 无 GPU 后端, 约定为 B8G8R8A8_UNORM 与 SDL SDR 默认一致。
    pub fn swapchainFormat(self: *Rhi, w: *Window) rhi.TextureFormat {
        _ = self;
        _ = w;
        return .b8g8r8a8_unorm;
    }
    pub fn createTexture(self: *Rhi, desc: rhi.TextureDesc) !rhi.TextureId {
        _ = desc;
        return self.nextId(rhi.TextureId);
    }
    pub fn createBuffer(self: *Rhi, usage: rhi.BufferUsage, size: u32) !rhi.BufferId {
        _ = usage;
        _ = size;
        return self.nextId(rhi.BufferId);
    }
    pub fn createTransferBuffer(self: *Rhi, size: u32) !rhi.TransferBufferId {
        _ = size;
        return self.nextId(rhi.TransferBufferId);
    }
    pub fn createSampler(self: *Rhi, desc: rhi.SamplerDescriptor) !rhi.SamplerId {
        _ = desc;
        return self.nextId(rhi.SamplerId);
    }
    pub fn createShader(self: *Rhi, binary: rhi.ShaderBinary) !rhi.ShaderId {
        _ = binary;
        return self.nextId(rhi.ShaderId);
    }
    pub fn createPipeline(self: *Rhi, desc: rhi.PipelineDescriptor) !rhi.PipelineId {
        _ = desc;
        return self.nextId(rhi.PipelineId);
    }
    pub fn mapTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) ?[]u8 {
        _ = self;
        _ = id;
        return null;
    }
    pub fn unmapTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) void {
        _ = self;
        _ = id;
    }
    pub fn releaseTexture(self: *Rhi, id: rhi.TextureId) void {
        _ = self;
        _ = id;
    }
    pub fn releaseBuffer(self: *Rhi, id: rhi.BufferId) void {
        _ = self;
        _ = id;
    }
    pub fn releaseTransferBuffer(self: *Rhi, id: rhi.TransferBufferId) void {
        _ = self;
        _ = id;
    }
    pub fn releaseSampler(self: *Rhi, id: rhi.SamplerId) void {
        _ = self;
        _ = id;
    }
    pub fn releaseShader(self: *Rhi, id: rhi.ShaderId) void {
        _ = self;
        _ = id;
    }
    pub fn releasePipeline(self: *Rhi, id: rhi.PipelineId) void {
        _ = self;
        _ = id;
    }
};

pub const Frame = struct { cmd: Cmd, width: u32, height: u32 };

pub const Cmd = struct {
    pub fn beginCopyPass(self: Cmd) ?CopyPass {
        _ = self;
        return .{};
    }
    pub fn beginRenderPass(self: Cmd, targets: []const rhi.ColorTarget) ?RenderPass {
        _ = self;
        _ = targets;
        return .{};
    }
    pub fn pushVertexUniformData(self: Cmd, slot: u32, data: []const u8) void {
        _ = self;
        _ = slot;
        _ = data;
    }
};

pub const CopyPass = struct {
    pub fn uploadToTexture(self: CopyPass, src: rhi.TransferBufferId, offset: u32, dst: rhi.TextureId, region: rhi.TextureRegion) void {
        _ = self;
        _ = src;
        _ = offset;
        _ = dst;
        _ = region;
    }
    pub fn uploadToBuffer(self: CopyPass, src: rhi.TransferBufferId, offset: u32, dst: rhi.BufferId, dst_offset: u32, size: u32) void {
        _ = self;
        _ = src;
        _ = offset;
        _ = dst;
        _ = dst_offset;
        _ = size;
    }
    pub fn end(self: CopyPass) void {
        _ = self;
    }
};

pub const RenderPass = struct {
    pub fn bindPipeline(self: RenderPass, id: rhi.PipelineId) void {
        _ = self;
        _ = id;
    }
    pub fn bindVertexBuffers(self: RenderPass, first_slot: u32, bindings: []const rhi.BufferBinding) void {
        _ = self;
        _ = first_slot;
        _ = bindings;
    }
    pub fn bindIndexBuffer(self: RenderPass, binding: rhi.BufferBinding, element_size: rhi.IndexElementSize) void {
        _ = self;
        _ = binding;
        _ = element_size;
    }
    pub fn bindFragmentSamplers(self: RenderPass, first_slot: u32, bindings: []const rhi.TextureSamplerBinding) void {
        _ = self;
        _ = first_slot;
        _ = bindings;
    }
    pub fn drawPrimitives(self: RenderPass, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void {
        _ = self;
        _ = vertex_count;
        _ = instance_count;
        _ = first_vertex;
        _ = first_instance;
    }
    pub fn drawIndexedPrimitives(self: RenderPass, index_count: u32, instance_count: u32, first_index: u32, vertex_offset: i32, first_instance: u32) void {
        _ = self;
        _ = index_count;
        _ = instance_count;
        _ = first_index;
        _ = vertex_offset;
        _ = first_instance;
    }
    pub fn setScissor(self: RenderPass, rect: rhi.Rect) void {
        _ = self;
        _ = rect;
    }
    pub fn setViewport(self: RenderPass, vp: rhi.Viewport) void {
        _ = self;
        _ = vp;
    }
    pub fn end(self: RenderPass) void {
        _ = self;
    }
};
