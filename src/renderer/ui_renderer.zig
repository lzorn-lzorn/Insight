//! 完整 UIRenderer(renderer 层): 把 Merak 控件树按布局规则转成 2D 绘制批次,
//! 经 generic RHI 提交(SDL_GPU)。单管线 + 材质化 shader:
//!
//! - M1 合批与材质化: 顶点带 aux(w,h,radius,stroke), 圆角矩形/描边在 shader 内 SDF,
//!   不再按尺寸生成 CPU 纹理; 连续同纹理+同裁剪的命令自动合并为一个 draw。
//! - M2 字形图集 + 回退(font_atlas.zig)、九宫格(Image.nine_patch)、scissor 裁剪(clip_children)。
//! - M3 离屏合成(CanvasPanel.opacity < 1)、阴影(CPU 模糊缓存)、异步图片解码(image_loader.zig)。
//! - M4 Grid/StackPanel 布局、文本换行/行距/最大行数、hover/pressed 交互态。
//!
//! 坐标系: 布局用"点"; 纹理按 displayScale 放大生成; 顶点位置换算 NDC。

const std = @import("std");
const platform = @import("../platform.zig");
const rhi = platform.generic.rhi;
const registry = @import("../infra/registry.zig");
const font = @import("../infra/font.zig");
const atlas_mod = @import("font_atlas.zig");
const loader_mod = @import("image_loader.zig");

pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };
pub const Size = struct { w: f32 = 0, h: f32 = 0 };

pub const HitRegion = struct {
    window: u64,
    rect: Rect,
    handler: []const u8,
    /// @intFromPtr(控件指针); 交互态(悬停/按下)用。
    widget: usize,
};

const Vertex = extern struct {
    pos: [2]f32,
    uv: [2]f32,
    color: [4]u8,
    /// shape 模式: (w_px, h_px, radius_px, stroke_px); 纹理模式: (0,0,0,-1)
    aux: [4]f32,
};

const DrawCmd = struct {
    tex: rhi.TextureId,
    first: u32,
    count: u32,
    clip: u32, // 0 = 无裁剪; 否则 clips[i-1]
};

/// 裁剪矩形(点坐标; 渲染时按 scale 换算像素)。
const Clip = Rect;

const TexInfo = struct { id: rhi.TextureId, width: u32, height: u32 };

const Upload = struct { tex: rhi.TextureId, data: []u8, w: u32, h: u32, tb: rhi.TransferBufferId };

const Pending = struct { key: []const u8, white_transparent: bool };

/// 离屏层(CanvasPanel.opacity < 1 的子树)。
const Layer = struct {
    tex: rhi.TextureId,
    rect: Rect, // 点坐标(合成位置)
    opacity: f32,
    first: u32,
    count: u32,
    cmds: std.ArrayListUnmanaged(DrawCmd) = .empty,
};

const GlyphRun = struct { cp: u21, advance: f32 }; // advance 单位: 点

/// 行度量(点单位; 由字体像素度量按 scale 换算)。
const PtMetrics = struct { ascent: f32, descent: f32, line_height: f32 };

const VERTEX_CAP: u32 = 1 << 20;

const vs_msl: [:0]const u8 =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct VSIn {
    \\    float2 pos [[attribute(0)]];
    \\    float2 uv [[attribute(1)]];
    \\    float4 color [[attribute(2)]];
    \\    float4 aux [[attribute(3)]];
    \\};
    \\struct VSOut {
    \\    float4 position [[position]];
    \\    float2 uv [[user(locn0)]];
    \\    float4 color [[user(locn1)]];
    \\    float4 aux [[user(locn2)]];
    \\};
    \\vertex VSOut vs_main(VSIn in [[stage_in]]) {
    \\    VSOut out;
    \\    out.position = float4(in.pos.x, in.pos.y, 0.0, 1.0);
    \\    out.uv = in.uv;
    \\    out.color = in.color;
    \\    out.aux = in.aux;
    \\    return out;
    \\}
    \\
;
const fs_msl: [:0]const u8 =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct FSIn {
    \\    float2 uv [[user(locn0)]];
    \\    float4 color [[user(locn1)]];
    \\    float4 aux [[user(locn2)]];
    \\};
    \\static float sdRoundBox(float2 p, float2 halfSize, float r) {
    \\    float2 q = abs(p) - halfSize + r;
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\fragment float4 fs_main(FSIn in [[stage_in]],
    \\                        texture2d<float> tex [[texture(0)]],
    \\                        sampler smp [[sampler(0)]])
    \\{
    \\    float4 t = tex.sample(smp, in.uv);
    \\    if (in.aux.x > 0.0) {
    \\        float2 halfSize = in.aux.xy * 0.5;
    \\        float r = in.aux.z;
    \\        float stroke = in.aux.w;
    \\        float2 local = (in.uv - 0.5) * in.aux.xy;
    \\        float d = sdRoundBox(local, halfSize, r);
    \\        float aa = max(fwidth(d), 0.5);
    \\        float cov;
    \\        if (stroke > 0.0) {
    \\            cov = clamp(0.5 + (stroke * 0.5 - abs(d)) / aa, 0.0, 1.0);
    \\        } else {
    \\            cov = 1.0 - smoothstep(-aa, aa, d);
    \\        }
    \\        t = float4(1.0, 1.0, 1.0, cov);
    \\    }
    \\    return t * in.color;
    \\}
    \\
;

// D3D12/Vulkan 后端用预编译二进制(源: shaders/ui_common.hlsl + 变体, dxc 编译;
// 重编: build/compile-shaders.ps1)。Metal 后端直接吃上面的 MSL 源码。
// 按 Rhi 能力 preferred_shader_format 选择。
const vs_dxil: []const u8 = @embedFile("shaders/ui_vs.dxil");
const fs_dxil: []const u8 = @embedFile("shaders/ui_fs.dxil");
const vs_spv: []const u8 = @embedFile("shaders/ui_vs.spv");
const fs_spv: []const u8 = @embedFile("shaders/ui_fs.spv");

pub const UiRenderer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    device: *platform.Rhi,
    asset_root: []const u8,
    fonts: font.FontSet,
    atlas: atlas_mod.FontAtlas,
    loader: *loader_mod.Loader,
    sampler: rhi.SamplerId,
    pipeline: rhi.PipelineId,
    white: TexInfo,
    transparent: TexInfo,
    vbuf: rhi.BufferId,
    vtransfer: rhi.TransferBufferId,
    vertices: std.ArrayListUnmanaged(Vertex) = .empty,
    cmds: std.ArrayListUnmanaged(DrawCmd) = .empty,
    clips: std.ArrayListUnmanaged(Clip) = .empty,
    layers: std.ArrayListUnmanaged(Layer) = .empty,
    uploads: std.ArrayListUnmanaged(Upload) = .empty,
    images: std.StringHashMapUnmanaged(TexInfo) = .empty,
    shapes: std.StringHashMapUnmanaged(TexInfo) = .empty,
    offscreens: std.StringHashMapUnmanaged(TexInfo) = .empty,
    pending: std.AutoHashMapUnmanaged(u64, Pending) = .empty,
    pending_keys: std.StringHashMapUnmanaged(u64) = .empty,
    next_req: u64 = 1,
    hit: std.ArrayListUnmanaged(HitRegion) = .empty,
    owned_transfers: std.ArrayListUnmanaged(rhi.TransferBufferId) = .empty,
    layer_results: std.ArrayListUnmanaged(loader_mod.Result) = .empty,
    pt_w: f32 = 0,
    pt_h: f32 = 0,
    scale: f32 = 1,
    cur_window: u64 = 0,
    hovered: usize = 0,
    pressed: usize = 0,
    cur_layer: ?usize = null,
    cur_layer_base: u32 = 0,
    clip_origin: Rect = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        device: *platform.Rhi,
        window: *platform.Window,
        asset_root: []const u8,
    ) !UiRenderer {
        var fonts = try font.FontSet.init(allocator, io);
        errdefer fonts.deinit();

        var atlas = try atlas_mod.FontAtlas.init(allocator, device);
        errdefer atlas.deinit();

        const loader = try loader_mod.Loader.init(allocator, io);
        errdefer loader.deinit();

        const sampler = try device.createSampler(.{
            .address_u = .clamp_to_edge,
            .address_v = .clamp_to_edge,
            .address_w = .clamp_to_edge,
        });
        errdefer device.releaseSampler(sampler);

        const vbuf = try device.createBuffer(.vertex, VERTEX_CAP);
        errdefer device.releaseBuffer(vbuf);
        const vtransfer = try device.createTransferBuffer(VERTEX_CAP);
        errdefer device.releaseTransferBuffer(vtransfer);

        const sw_format = device.swapchainFormat(window);
        // 着色器按后端选格式: D3D12 → DXIL, Vulkan → SPIRV, Metal → MSL。
        const shader_fmt = device.getCapabilities().preferred_shader_format;
        const vsh = switch (shader_fmt) {
            .dxil => try device.createShader(.{ .format = .dxil, .stage = .vertex, .entrypoint = "vs_main", .code = vs_dxil }),
            .spirv => try device.createShader(.{ .format = .spirv, .stage = .vertex, .entrypoint = "vs_main", .code = vs_spv }),
            .msl => try device.createShader(.{ .format = .msl, .stage = .vertex, .entrypoint = "vs_main", .code = vs_msl }),
        };
        defer device.releaseShader(vsh);
        const fsh = switch (shader_fmt) {
            .dxil => try device.createShader(.{ .format = .dxil, .stage = .fragment, .entrypoint = "fs_main", .code = fs_dxil }),
            .spirv => try device.createShader(.{ .format = .spirv, .stage = .fragment, .entrypoint = "fs_main", .code = fs_spv }),
            .msl => try device.createShader(.{ .format = .msl, .stage = .fragment, .entrypoint = "fs_main", .code = fs_msl }),
        };
        defer device.releaseShader(fsh);

        const layouts = [_]rhi.VertexBufferLayout{.{
            .binding = 0,
            .stride = @sizeOf(Vertex),
            .rate = .per_vertex,
        }};
        const attrs = [_]rhi.VertexAttribute{
            .{ .location = 0, .binding = 0, .offset = 0, .format = .float2 },
            .{ .location = 1, .binding = 0, .offset = 8, .format = .float2 },
            .{ .location = 2, .binding = 0, .offset = 16, .format = .ubyte4_norm },
            .{ .location = 3, .binding = 0, .offset = 20, .format = .float4 },
        };
        const pipeline = try device.createPipeline(.{
            .vertex_shader = vsh,
            .fragment_shader = fsh,
            .target_format = sw_format,
            .vertex_input = .{ .buffers = &layouts, .attributes = &attrs },
            .blend = .{
                .enable = true,
                .color = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
                .alpha = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
            },
        });
        errdefer device.releasePipeline(pipeline);

        var self = UiRenderer{
            .allocator = allocator,
            .io = io,
            .device = device,
            .asset_root = asset_root,
            .fonts = fonts,
            .atlas = atlas,
            .loader = loader,
            .sampler = sampler,
            .pipeline = pipeline,
            .white = undefined,
            .transparent = undefined,
            .vbuf = vbuf,
            .vtransfer = vtransfer,
        };
        self.white = try self.createSolidTex(255, 255, 255, 255);
        self.transparent = try self.createSolidTex(0, 0, 0, 0);
        return self;
    }

    pub fn deinit(self: *UiRenderer) void {
        for (self.uploads.items) |u| self.allocator.free(u.data);
        self.uploads.deinit(self.allocator);
        for (self.layer_results.items) |r| {
            if (r.pixels.len > 0) self.allocator.free(r.pixels);
        }
        self.layer_results.deinit(self.allocator);
        self.vertices.deinit(self.allocator);
        self.cmds.deinit(self.allocator);
        self.clips.deinit(self.allocator);
        for (self.layers.items) |*l| l.cmds.deinit(self.allocator);
        self.layers.deinit(self.allocator);
        self.hit.deinit(self.allocator);

        var it = self.images.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.device.releaseTexture(e.value_ptr.id);
        }
        self.images.deinit(self.allocator);
        var it2 = self.shapes.iterator();
        while (it2.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.device.releaseTexture(e.value_ptr.id);
        }
        self.shapes.deinit(self.allocator);
        var it3 = self.offscreens.iterator();
        while (it3.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.device.releaseTexture(e.value_ptr.id);
        }
        self.offscreens.deinit(self.allocator);
        // pending 的 key 与 pending_keys 的 key 是同一块内存, 只释放一次。
        var it4 = self.pending.valueIterator();
        while (it4.next()) |p| self.allocator.free(p.key);
        self.pending.deinit(self.allocator);
        self.pending_keys.deinit(self.allocator);

        self.device.releaseTexture(self.white.id);
        self.device.releaseTexture(self.transparent.id);
        for (self.owned_transfers.items) |tb| self.device.releaseTransferBuffer(tb);
        self.owned_transfers.deinit(self.allocator);

        self.device.releaseTransferBuffer(self.vtransfer);
        self.device.releaseBuffer(self.vbuf);
        self.device.releasePipeline(self.pipeline);
        self.device.releaseSampler(self.sampler);
        self.atlas.deinit();
        self.loader.deinit();
        self.fonts.deinit();
    }

    fn createSolidTex(self: *UiRenderer, r: u8, g: u8, b: u8, a: u8) !TexInfo {
        const dim: u32 = 8; // Metal 上传要求 bytesPerRow 对齐, 不用 1x1
        const id = try self.device.createTexture(.{
            .format = .r8g8b8a8_unorm,
            .usage = .sampler,
            .width = dim,
            .height = dim,
        });
        const data = try self.allocator.alloc(u8, @as(usize, dim) * dim * 4);
        var i: usize = 0;
        while (i < data.len) : (i += 4) {
            data[i] = r;
            data[i + 1] = g;
            data[i + 2] = b;
            data[i + 3] = a;
        }
        try self.uploads.append(self.allocator, .{ .tex = id, .data = data, .w = dim, .h = dim, .tb = undefined });
        return .{ .id = id, .width = dim, .height = dim };
    }

    fn createUploadTexture(self: *UiRenderer, data: []u8, w: u32, h: u32) !TexInfo {
        const id = try self.device.createTexture(.{
            .format = .r8g8b8a8_unorm,
            .usage = .sampler,
            .width = w,
            .height = h,
        });
        try self.uploads.append(self.allocator, .{ .tex = id, .data = data, .w = w, .h = h, .tb = undefined });
        return .{ .id = id, .width = w, .height = h };
    }

    // ============================ 帧接口 ============================

    pub fn beginFrame(self: *UiRenderer) void {
        // 上一帧命令已提交: 此刻释放图集扩容退役的旧纹理是安全的。
        self.atlas.releaseRetired();
        self.hit.clearRetainingCapacity();
    }

    pub fn setPointer(self: *UiRenderer, hovered: usize, pressed: usize) void {
        self.hovered = hovered;
        self.pressed = pressed;
    }

    pub fn prepare(self: *UiRenderer, window_id: u64, pt_size: Size, scale: f32, root: *registry.Widget) !void {
        self.cur_window = window_id;
        self.pt_w = pt_size.w;
        self.pt_h = pt_size.h;
        self.scale = if (scale > 0.1) scale else 1.0;
        self.vertices.clearRetainingCapacity();
        self.cmds.clearRetainingCapacity();
        self.clips.clearRetainingCapacity();
        for (self.layers.items) |*l| l.cmds.deinit(self.allocator);
        self.layers.clearRetainingCapacity();
        self.cur_layer = null;
        self.clip_origin = .{};

        const root_rect = Rect{ .x = 0, .y = 0, .w = pt_size.w, .h = pt_size.h };
        try self.drawNode(root, root_rect, 0);
    }

    pub fn render(self: *UiRenderer, frame: anytype) void {
        const cmd = frame.cmd;

        // 0) 异步解码结果落地
        self.drainImages();

        // 1) transfer 映射
        var vbytes: u32 = 0;
        if (self.vertices.items.len > 0) {
            const bytes = std.mem.sliceAsBytes(self.vertices.items);
            const n: usize = @min(bytes.len, VERTEX_CAP);
            if (self.device.mapTransferBuffer(self.vtransfer)) |dst| {
                const dp: [*]u8 = @ptrCast(dst);
                @memcpy(dp[0..n], bytes[0..n]);
                self.device.unmapTransferBuffer(self.vtransfer);
                vbytes = @intCast(n);
            }
        }
        for (self.uploads.items) |*u| {
            const tb = self.device.createTransferBuffer(@intCast(u.data.len)) catch continue;
            u.tb = tb;
            if (self.device.mapTransferBuffer(tb)) |dst| {
                const dp: [*]u8 = @ptrCast(dst);
                @memcpy(dp[0..u.data.len], u.data);
                self.device.unmapTransferBuffer(tb);
            }
        }
        // 字形图集整图上传(RGBA8: 白字形 + 覆盖率 alpha)
        var atlas_tb: rhi.TransferBufferId = .{ .index = 0, .generation = 0 };
        var atlas_upload: bool = false;
        if (self.atlas.takeDirty()) {
            const n = @as(usize, self.atlas.size) * self.atlas.size * 4;
            const tb: ?rhi.TransferBufferId = self.device.createTransferBuffer(@intCast(n)) catch null;
            if (tb) |t| {
                if (self.device.mapTransferBuffer(t)) |dst| {
                    const dp: [*]u8 = @ptrCast(dst);
                    @memcpy(dp[0..n], self.atlas.pixels[0..n]);
                    self.device.unmapTransferBuffer(t);
                }
                atlas_tb = t;
                atlas_upload = true;
            }
        }

        // 2) copy pass
        if (vbytes > 0 or self.uploads.items.len > 0 or atlas_upload) {
            if (cmd.beginCopyPass()) |copy| {
                if (vbytes > 0) copy.uploadToBuffer(self.vtransfer, 0, self.vbuf, 0, vbytes);
                for (self.uploads.items) |u| {
                    copy.uploadToTexture(u.tb, 0, u.tex, .{ .w = u.w, .h = u.h });
                }
                if (atlas_upload) {
                    copy.uploadToTexture(atlas_tb, 0, self.atlas.tex, .{ .w = self.atlas.size, .h = self.atlas.size });
                }
                copy.end();
            }
        }
        for (self.uploads.items) |u| {
            self.allocator.free(u.data);
            self.owned_transfers.append(self.allocator, u.tb) catch {};
        }
        self.uploads.clearRetainingCapacity();
        if (atlas_upload) {
            self.owned_transfers.append(self.allocator, atlas_tb) catch {};
        }

        // 3) 离屏层
        for (self.layers.items) |*layer| {
            const pass = cmd.beginRenderPass(&.{.{ .texture = .{
                .id = layer.tex,
                .clear = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .load = .clear,
                .store = .store,
            } }}) orelse continue;
            const lw: u32 = @intFromFloat(@ceil(layer.rect.w * self.scale));
            const lh: u32 = @intFromFloat(@ceil(layer.rect.h * self.scale));
            self.renderCommands(pass, layer.cmds.items, .{ lw, lh });
            pass.end();
        }

        // 4) 主 pass
        const pass = cmd.beginRenderPass(&.{.{ .swapchain = .{
            .clear = .{ .r = 0.06, .g = 0.09, .b = 0.14, .a = 1.0 },
        } }}) orelse return;
        // 视口/裁剪以实际交换链纹理尺寸为准(点×scale 存在浮点往返与窗口尺寸
        // 变化时间差, 越界 scissor 会被 SDL 断言终止); headless 后端回落到计算值。
        const vw: u32 = if (frame.width > 0) frame.width else @intFromFloat(@ceil(self.pt_w * self.scale));
        const vh: u32 = if (frame.height > 0) frame.height else @intFromFloat(@ceil(self.pt_h * self.scale));
        self.renderCommands(pass, self.cmds.items, .{ vw, vh });
        pass.end();
    }

    /// 通用命令提交: 绑定管线/顶点缓冲, 按 (tex, clip) 分组, clip 变化时设 scissor。
    /// viewport_px: 当前渲染目标的像素尺寸(clip=0 时默认 scissor)。
    fn renderCommands(self: *UiRenderer, pass: anytype, cmds: []const DrawCmd, viewport_px: [2]u32) void {
        if (cmds.len == 0) return;
        pass.bindPipeline(self.pipeline);
        pass.bindVertexBuffers(0, &.{.{ .buffer = self.vbuf, .offset = 0 }});
        var last_tex: rhi.TextureId = .{ .index = 0, .generation = 0 };
        var last_clip: u32 = 0;
        var tex_bound = false;
        var clip_set = false;
        for (cmds) |c| {
            if (!tex_bound or c.tex.index != last_tex.index or c.tex.generation != last_tex.generation) {
                pass.bindFragmentSamplers(0, &.{.{ .texture = c.tex, .sampler = self.sampler }});
                last_tex = c.tex;
                tex_bound = true;
            }
            if (!clip_set or c.clip != last_clip) {
                const r = self.clipToPx(c.clip, viewport_px);
                if (r.w > 0 and r.h > 0) {
                    pass.setScissor(r);
                }
                last_clip = c.clip;
                clip_set = true;
            }
            pass.drawPrimitives(c.count, 1, c.first, 0);
        }
    }

    fn clipToPx(self: *UiRenderer, clip_id: u32, viewport_px: [2]u32) rhi.Rect {
        const vw: i32 = @intCast(viewport_px[0]);
        const vh: i32 = @intCast(viewport_px[1]);
        if (clip_id == 0 or clip_id > self.clips.items.len) {
            return .{ .x = 0, .y = 0, .w = vw, .h = vh };
        }
        const c = self.clips.items[clip_id - 1];
        const x: i32 = @intFromFloat(@floor(c.x * self.scale));
        const y: i32 = @intFromFloat(@floor(c.y * self.scale));
        const w: i32 = @intFromFloat(@ceil(c.w * self.scale));
        const h: i32 = @intFromFloat(@ceil(c.h * self.scale));
        // 与渲染目标求交: 浮点往返误差(点→像素→点)可能造成 1px 越界,
        // SDL 对越界 scissor 直接断言终止, 这里防御性钳制到目标内。
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x + w, vw);
        const y1 = @min(y + h, vh);
        if (x1 <= x0 or y1 <= y0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    // ============================ 命中测试 ============================

    pub fn hitTest(self: *const UiRenderer, window_id: u64, x: f32, y: f32) ?*const HitRegion {
        var i: usize = self.hit.items.len;
        while (i > 0) {
            i -= 1;
            const h = &self.hit.items[i];
            if (h.window != window_id) continue;
            if (x >= h.rect.x and x <= h.rect.x + h.rect.w and y >= h.rect.y and y <= h.rect.y + h.rect.h) {
                return h;
            }
        }
        return null;
    }

    // ============================ 绘制原语 ============================

    fn targetCmds(self: *UiRenderer) *std.ArrayListUnmanaged(DrawCmd) {
        if (self.cur_layer) |li| return &self.layers.items[li].cmds;
        return &self.cmds;
    }

    fn pushQuad(self: *UiRenderer, tex: rhi.TextureId, rect: Rect, uv: [4]f32, color: [4]u8, aux: [4]f32, clip: u32) !void {
        if (rect.w <= 0 or rect.h <= 0) return;
        const x0 = rect.x / self.pt_w * 2.0 - 1.0;
        const x1 = (rect.x + rect.w) / self.pt_w * 2.0 - 1.0;
        const y0 = 1.0 - rect.y / self.pt_h * 2.0;
        const y1 = 1.0 - (rect.y + rect.h) / self.pt_h * 2.0;

        const first: u32 = @intCast(self.vertices.items.len);
        const verts = [_]Vertex{
            .{ .pos = .{ x0, y0 }, .uv = .{ uv[0], uv[1] }, .color = color, .aux = aux },
            .{ .pos = .{ x1, y0 }, .uv = .{ uv[2], uv[1] }, .color = color, .aux = aux },
            .{ .pos = .{ x0, y1 }, .uv = .{ uv[0], uv[3] }, .color = color, .aux = aux },
            .{ .pos = .{ x1, y0 }, .uv = .{ uv[2], uv[1] }, .color = color, .aux = aux },
            .{ .pos = .{ x1, y1 }, .uv = .{ uv[2], uv[3] }, .color = color, .aux = aux },
            .{ .pos = .{ x0, y1 }, .uv = .{ uv[0], uv[3] }, .color = color, .aux = aux },
        };
        try self.vertices.appendSlice(self.allocator, &verts);

        // 合批: 与上一条命令同纹理 + 同裁剪则合并顶点范围
        const cmds = self.targetCmds();
        if (cmds.items.len > 0) {
            const last = &cmds.items[cmds.items.len - 1];
            if (last.tex.index == tex.index and last.tex.generation == tex.generation and last.clip == clip) {
                last.count += 6;
                return;
            }
        }
        try cmds.append(self.allocator, .{ .tex = tex, .first = first, .count = 6, .clip = clip });
    }

    fn drawGradient(self: *UiRenderer, rect: Rect, top: [4]u8, bottom: [4]u8, clip: u32) !void {
        if (rect.w <= 0 or rect.h <= 0) return;
        const x0 = rect.x / self.pt_w * 2.0 - 1.0;
        const x1 = (rect.x + rect.w) / self.pt_w * 2.0 - 1.0;
        const y0 = 1.0 - rect.y / self.pt_h * 2.0;
        const y1 = 1.0 - (rect.y + rect.h) / self.pt_h * 2.0;
        const aux = [4]f32{ 0, 0, 0, -1 };
        const first: u32 = @intCast(self.vertices.items.len);
        const verts = [_]Vertex{
            .{ .pos = .{ x0, y0 }, .uv = .{ 0, 0 }, .color = top, .aux = aux },
            .{ .pos = .{ x1, y0 }, .uv = .{ 1, 0 }, .color = top, .aux = aux },
            .{ .pos = .{ x0, y1 }, .uv = .{ 0, 1 }, .color = bottom, .aux = aux },
            .{ .pos = .{ x1, y0 }, .uv = .{ 1, 0 }, .color = top, .aux = aux },
            .{ .pos = .{ x1, y1 }, .uv = .{ 1, 1 }, .color = bottom, .aux = aux },
            .{ .pos = .{ x0, y1 }, .uv = .{ 0, 1 }, .color = bottom, .aux = aux },
        };
        try self.vertices.appendSlice(self.allocator, &verts);
        const cmds = self.targetCmds();
        if (cmds.items.len > 0) {
            const last = &cmds.items[cmds.items.len - 1];
            if (last.tex.index == self.white.id.index and last.tex.generation == self.white.id.generation and last.clip == clip) {
                last.count += 6;
                return;
            }
        }
        try cmds.append(self.allocator, .{ .tex = self.white.id, .first = first, .count = 6, .clip = clip });
    }

    /// 实心矩形(shader SDF, r=0)。
    fn drawRect(self: *UiRenderer, rect: Rect, color: [4]u8, clip: u32) !void {
        try self.pushQuad(self.white.id, rect, .{ 0, 0, 1, 1 }, color, .{ rect.w * self.scale, rect.h * self.scale, 0, 0 }, clip);
    }

    /// 圆角矩形 / 描边(shader SDF)。
    fn drawRounded(self: *UiRenderer, rect: Rect, radius_pt: f32, stroke_pt: f32, color: [4]u8, clip: u32) !void {
        const aux = [4]f32{ rect.w * self.scale, rect.h * self.scale, radius_pt * self.scale, stroke_pt * self.scale };
        try self.pushQuad(self.white.id, rect, .{ 0, 0, 1, 1 }, color, aux, clip);
    }

    fn drawTex(self: *UiRenderer, info: TexInfo, rect: Rect, uv: [4]f32, color: [4]u8, clip: u32) !void {
        try self.pushQuad(info.id, rect, uv, color, .{ 0, 0, 0, -1 }, clip);
    }

    /// 阴影: CPU 生成模糊 SDF 纹理(缓存), 纹理模式绘制。
    fn drawShadow(self: *UiRenderer, rect: Rect, radius_pt: f32, blur_pt: f32, color: [4]u8, clip: u32) !void {
        if (color[3] == 0) return;
        const blur_px: u32 = @intFromFloat(@ceil(blur_pt * self.scale));
        const wpx: u32 = @as(u32, @intFromFloat(@ceil(rect.w * self.scale))) + blur_px * 2;
        const hpx: u32 = @as(u32, @intFromFloat(@ceil(rect.h * self.scale))) + blur_px * 2;
        if (wpx == 0 or hpx == 0) return;
        const key = try std.fmt.allocPrint(self.allocator, "shadow:{d}x{d}:{d:.1}:{d}", .{ wpx, hpx, radius_pt * self.scale, blur_px });
        const info = try self.getOrCreateShadow(key, wpx, hpx, radius_pt * self.scale, blur_px);
        const dest = Rect{
            .x = rect.x - @as(f32, @floatFromInt(blur_px)) / self.scale,
            .y = rect.y - @as(f32, @floatFromInt(blur_px)) / self.scale,
            .w = @as(f32, @floatFromInt(wpx)) / self.scale,
            .h = @as(f32, @floatFromInt(hpx)) / self.scale,
        };
        try self.drawTex(info, dest, .{ 0, 0, 1, 1 }, color, clip);
    }

    fn drawFolderIcon(self: *UiRenderer, rect: Rect, color: [4]u8, clip: u32) !void {
        const wpx: u32 = @intFromFloat(@ceil(rect.w * self.scale));
        const hpx: u32 = @intFromFloat(@ceil(rect.h * self.scale));
        if (wpx == 0 or hpx == 0) return;
        const key = try std.fmt.allocPrint(self.allocator, "folder:{d}x{d}", .{ wpx, hpx });
        const info = try self.getOrCreateShape(key, wpx, hpx, true);
        try self.drawTex(info, rect, .{ 0, 0, 1, 1 }, color, clip);
    }

    fn getOrCreateShape(self: *UiRenderer, key: []const u8, wpx: u32, hpx: u32, folder: bool) !TexInfo {
        if (self.shapes.get(key)) |info| {
            self.allocator.free(key);
            return info;
        }
        const data = if (folder)
            try makeFolderIcon(self.allocator, wpx, hpx)
        else
            try makeRoundedTexture(self.allocator, wpx, hpx);
        const info = try self.createUploadTexture(data, wpx, hpx);
        try self.shapes.put(self.allocator, key, info);
        return info;
    }

    fn getOrCreateShadow(self: *UiRenderer, key: []const u8, wpx: u32, hpx: u32, radius: f32, blur: u32) !TexInfo {
        if (self.shapes.get(key)) |info| {
            self.allocator.free(key);
            return info;
        }
        const data = try makeShadowTexture(self.allocator, wpx, hpx, radius, blur);
        const info = try self.createUploadTexture(data, wpx, hpx);
        try self.shapes.put(self.allocator, key, info);
        return info;
    }

    fn getOffscreen(self: *UiRenderer, wpx: u32, hpx: u32) !TexInfo {
        const key = try std.fmt.allocPrint(self.allocator, "off:{d}x{d}", .{ wpx, hpx });
        if (self.offscreens.get(key)) |info| {
            self.allocator.free(key);
            return info;
        }
        const usage: rhi.TextureUsage = @enumFromInt(
            @as(u32, @intFromEnum(rhi.TextureUsage.sampler)) | @as(u32, @intFromEnum(rhi.TextureUsage.color_target)),
        );
        const id = try self.device.createTexture(.{
            .format = .r8g8b8a8_unorm,
            .usage = usage,
            .width = wpx,
            .height = hpx,
        });
        try self.offscreens.put(self.allocator, key, .{ .id = id, .width = wpx, .height = hpx });
        return .{ .id = id, .width = wpx, .height = hpx };
    }

    // ============================ 图片(异步) ============================

    fn getImage(self: *UiRenderer, path: []const u8, white_transparent: bool) anyerror!TexInfo {
        const key = if (white_transparent)
            try std.fmt.allocPrint(self.allocator, "{s}#wt", .{path})
        else
            try self.allocator.dupe(u8, path);
        if (self.images.get(key)) |info| {
            self.allocator.free(key);
            return info;
        }
        if (self.pending_keys.get(key) != null) {
            self.allocator.free(key);
            return self.transparent; // 解码中, 先占位
        }
        // 提交异步解码(工作线程只拿完整路径, 不做 asset_root 拼接)
        const id = self.next_req;
        self.next_req += 1;
        const key_dup = try self.allocator.dupe(u8, key);
        self.allocator.free(key);
        const full = if (path.len > 0 and path[0] == '/')
            try self.allocator.dupe(u8, path)
        else
            try std.fs.path.join(self.allocator, &.{ self.asset_root, path });
        defer self.allocator.free(full);
        self.loader.submit(id, full) catch {
            self.allocator.free(key_dup);
            return self.transparent;
        };
        try self.pending.put(self.allocator, id, .{ .key = key_dup, .white_transparent = white_transparent });
        try self.pending_keys.put(self.allocator, key_dup, id);
        return self.transparent;
    }

    fn drainImages(self: *UiRenderer) void {
        self.layer_results.clearRetainingCapacity();
        self.loader.drain(&self.layer_results);
        for (self.layer_results.items) |res| {
            const p = self.pending.get(res.id) orelse {
                if (res.pixels.len > 0) self.allocator.free(res.pixels);
                continue;
            };
            var info = self.transparent;
            if (res.ok and res.pixels.len > 0) {
                if (p.white_transparent) {
                    var i: usize = 0;
                    while (i < res.pixels.len) : (i += 4) {
                        if (res.pixels[i] >= 250 and res.pixels[i + 1] >= 250 and res.pixels[i + 2] >= 250) {
                            res.pixels[i + 3] = 0;
                        }
                    }
                }
                info = self.createUploadTexture(res.pixels, res.w, res.h) catch blk: {
                    self.allocator.free(res.pixels);
                    break :blk self.transparent;
                };
                if (info.id.index == self.transparent.id.index and info.id.generation == self.transparent.id.generation) {
                    std.debug.print("image decode failed: {s}\n", .{p.key});
                } else {
                    std.debug.print("image decoded: {s} {d}x{d}\n", .{ p.key, res.w, res.h });
                }
            } else {
                if (res.pixels.len > 0) self.allocator.free(res.pixels);
                std.debug.print("image load failed: {s}\n", .{p.key});
            }
            // 先 remove(还需哈希 key), 再释放 key; 失败也缓存透明占位避免每帧重试
            _ = self.pending_keys.remove(p.key);
            _ = self.pending.remove(res.id);
            if (info.id.index == self.transparent.id.index and info.id.generation == self.transparent.id.generation) {
                self.images.put(self.allocator, p.key, self.transparent) catch self.allocator.free(p.key);
            } else {
                self.images.put(self.allocator, p.key, info) catch self.allocator.free(p.key);
            }
        }
    }

    // ============================ 布局辅助 ============================

    fn slotOf(w: *const registry.Widget) ?*const registry.Slot {
        return switch (w.*) {
            .TextBlock => |*t| if (t.slot) |*s| s else null,
            .Image => |*im| if (im.slot) |*s| s else null,
            .Button => |*b| if (b.slot) |*s| s else null,
            .CanvasPanel => |*cp| if (cp.slot) |*s| s else null,
            .HorizontalBox => |*hb| if (hb.slot) |*s| s else null,
            .VerticalBox => |*vb| if (vb.slot) |*s| s else null,
            .Grid => |*g| if (g.slot) |*s| s else null,
            .StackPanel => |*sp| if (sp.slot) |*s| s else null,
        };
    }

    fn flexOf(w: *const registry.Widget) registry.FlexibleSlot {
        if (slotOf(w)) |s| {
            return switch (s.*) {
                .FlexibleSlot => |f| f,
                else => .{},
            };
        }
        return .{};
    }

    fn gridSlotOf(w: *const registry.Widget) registry.GridSlot {
        if (slotOf(w)) |s| {
            return switch (s.*) {
                .GridSlot => |g| g,
                else => .{},
            };
        }
        return .{};
    }

    fn stackSlotOf(w: *const registry.Widget) registry.StackSlot {
        if (slotOf(w)) |s| {
            return switch (s.*) {
                .StackSlot => |st| st,
                else => .{},
            };
        }
        return .{};
    }

    fn presetAnchors(layout: registry.CanvasPreset) registry.Anchors {
        return switch (layout) {
            .TopLeft => .{ .min = .{ 0, 0 }, .max = .{ 0, 0 } },
            .TopCenter => .{ .min = .{ 0.5, 0 }, .max = .{ 0.5, 0 } },
            .TopRight => .{ .min = .{ 1, 0 }, .max = .{ 1, 0 } },
            .CenterLeft => .{ .min = .{ 0, 0.5 }, .max = .{ 0, 0.5 } },
            .Center => .{ .min = .{ 0.5, 0.5 }, .max = .{ 0.5, 0.5 } },
            .CenterRight => .{ .min = .{ 1, 0.5 }, .max = .{ 1, 0.5 } },
            .BottomLeft => .{ .min = .{ 0, 1 }, .max = .{ 0, 1 } },
            .BottomCenter => .{ .min = .{ 0.5, 1 }, .max = .{ 0.5, 1 } },
            .BottomRight => .{ .min = .{ 1, 1 }, .max = .{ 1, 1 } },
            .StretchTop => .{ .min = .{ 0, 0 }, .max = .{ 1, 0 } },
            .StretchCenter => .{ .min = .{ 0, 0.5 }, .max = .{ 1, 0.5 } },
            .StretchBottom => .{ .min = .{ 0, 1 }, .max = .{ 1, 1 } },
            .StretchLeft => .{ .min = .{ 0, 0 }, .max = .{ 0, 1 } },
            .StretchMiddle => .{ .min = .{ 0.5, 0 }, .max = .{ 0.5, 1 } },
            .StretchRight => .{ .min = .{ 1, 0 }, .max = .{ 1, 1 } },
            .StretchAll => .{ .min = .{ 0, 0 }, .max = .{ 1, 1 } },
        };
    }

    fn presetPivot(layout: registry.CanvasPreset) [2]f32 {
        return switch (layout) {
            .TopLeft => .{ 0, 0 },
            .TopCenter => .{ 0.5, 0 },
            .TopRight => .{ 1, 0 },
            .CenterLeft => .{ 0, 0.5 },
            .Center => .{ 0.5, 0.5 },
            .CenterRight => .{ 1, 0.5 },
            .BottomLeft => .{ 0, 1 },
            .BottomCenter => .{ 0.5, 1 },
            .BottomRight => .{ 1, 1 },
            .StretchTop => .{ 0.5, 0 },
            .StretchCenter => .{ 0.5, 0.5 },
            .StretchBottom => .{ 0.5, 1 },
            .StretchLeft => .{ 0, 0.5 },
            .StretchMiddle => .{ 0.5, 0.5 },
            .StretchRight => .{ 1, 0.5 },
            .StretchAll => .{ 0.5, 0.5 },
        };
    }

    fn placeCanvasSlot(slot: *const registry.CanvasSlot, parent: Rect, intrinsic: Size) Rect {
        var anchors = slot.anchors;
        var pivot = slot.pivot;
        if (!slot.anchors_explicit and slot.layout != .TopLeft) anchors = presetAnchors(slot.layout);
        if (!slot.pivot_explicit and slot.layout != .TopLeft) pivot = presetPivot(slot.layout);

        var r = Rect{};
        if (anchors.min[0] != anchors.max[0]) {
            r.x = parent.x + parent.w * anchors.min[0] + slot.offsets.start[0];
            r.w = parent.w * (anchors.max[0] - anchors.min[0]) - slot.offsets.start[0] - slot.offsets.end[0];
        } else {
            const sz = if (slot.size[0] > 0) slot.size[0] else intrinsic.w;
            r.x = parent.x + parent.w * anchors.min[0] + slot.position[0] - sz * pivot[0];
            r.w = sz;
        }
        if (anchors.min[1] != anchors.max[1]) {
            r.y = parent.y + parent.h * anchors.min[1] + slot.offsets.start[1];
            r.h = parent.h * (anchors.max[1] - anchors.min[1]) - slot.offsets.start[1] - slot.offsets.end[1];
        } else {
            const sz = if (slot.size[1] > 0) slot.size[1] else intrinsic.h;
            r.y = parent.y + parent.h * anchors.min[1] + slot.position[1] - sz * pivot[1];
            r.h = sz;
        }
        return r;
    }

    fn defaultPlace(parent: Rect, intrinsic: Size) Rect {
        return .{ .x = parent.x, .y = parent.y, .w = intrinsic.w, .h = intrinsic.h };
    }

    fn placeWidget(w: *const registry.Widget, parent: Rect, intrinsic: Size) Rect {
        if (slotOf(w)) |s| {
            return switch (s.*) {
                .CanvasSlot => |*cs| placeCanvasSlot(cs, parent, intrinsic),
                else => defaultPlace(parent, intrinsic),
            };
        }
        return defaultPlace(parent, intrinsic);
    }

    // ============================ 文本布局 ============================

    fn lineMetricsPt(self: *UiRenderer, weight: i32, size_pt: f32) PtMetrics {
        const px: i32 = @intFromFloat(@max(@round(size_pt * self.scale), 6.0));
        const m = self.fonts.lineMetrics(font.FontSet.faceIndex(weight), px);
        return .{
            .ascent = @as(f32, @floatFromInt(m.ascent)) / self.scale,
            .descent = @as(f32, @floatFromInt(m.descent)) / self.scale,
            .line_height = @as(f32, @floatFromInt(m.line_height)) / self.scale,
        };
    }

    /// 展开文本为字形序列(advance 单位为点)。
    fn buildRuns(self: *UiRenderer, text: []const u8, size_pt: f32, weight: i32, runs: *std.ArrayListUnmanaged(GlyphRun)) !void {
        const px: i32 = @intFromFloat(@max(@round(size_pt * self.scale), 6.0));
        var view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            const g = self.atlas.get(&self.fonts, weight, px, cp);
            const adv: f32 = if (g) |gg| @as(f32, @floatFromInt(gg.advance)) / self.scale else 0;
            try runs.append(self.allocator, .{ .cp = cp, .advance = adv });
        }
    }

    /// 贪心换行(优先在空格处断); 返回各行的 [start,end)。
    fn wrapLines(allocator: std.mem.Allocator, runs: []const GlyphRun, wrap_w: f32, lines: *std.ArrayListUnmanaged([2]usize)) !void {
        var start: usize = 0;
        var pen: f32 = 0;
        var last_space: ?usize = null;
        for (runs, 0..) |r, i| {
            pen += r.advance;
            if (r.cp == ' ') last_space = i;
            if (pen > wrap_w and i > start) {
                const brk = if (last_space) |ls| blk: {
                    if (ls > start) break :blk ls else break :blk i - 1;
                } else i - 1;
                try lines.append(allocator, .{ start, brk + 1 });
                start = brk + 1;
                pen = 0;
                last_space = null;
                var j = start;
                while (j <= i) : (j += 1) {
                    if (j >= runs.len) break;
                    pen += runs[j].advance;
                    if (runs[j].cp == ' ') last_space = j;
                }
            }
        }
        if (start < runs.len) {
            try lines.append(allocator, .{ start, runs.len });
        }
    }

    // ============================ 内在尺寸 ============================

    fn intrinsicSize(self: *UiRenderer, w: *const registry.Widget) anyerror!Size {
        switch (w.*) {
            .TextBlock => |*t| {
                if (t.text.len == 0) return .{};
                var runs: std.ArrayListUnmanaged(GlyphRun) = .empty;
                defer runs.deinit(self.allocator);
                try self.buildRuns(t.text, @floatFromInt(t.font_size), t.font_weight, &runs);
                var total: f32 = 0;
                for (runs.items) |r| total += r.advance;
                const m = self.lineMetricsPt(t.font_weight, @floatFromInt(t.font_size));
                return .{ .w = total, .h = m.line_height };
            },
            .Image => |*im| {
                if (im.source.len == 0) return .{};
                const info = try self.getImage(im.source, im.white_transparent);
                return .{ .w = @as(f32, @floatFromInt(info.width)) / self.scale, .h = @as(f32, @floatFromInt(info.height)) / self.scale };
            },
            .Button => |*b| {
                var content_w: f32 = 0;
                var content_h: f32 = 0;
                if (b.icon.len > 0) {
                    const iw: f32 = if (b.icon_size > 0) @floatFromInt(b.icon_size) else @round(@as(f32, @floatFromInt(b.font_size)) * 1.1);
                    content_w += iw;
                    content_h = @max(content_h, iw * 0.8);
                }
                if (b.text.len > 0) {
                    var runs: std.ArrayListUnmanaged(GlyphRun) = .empty;
                    defer runs.deinit(self.allocator);
                    try self.buildRuns(b.text, @floatFromInt(b.font_size), b.font_weight, &runs);
                    var tw: f32 = 0;
                    for (runs.items) |r| tw += r.advance;
                    const m = self.lineMetricsPt(b.font_weight, @floatFromInt(b.font_size));
                    if (b.icon.len > 0) content_w += 12;
                    content_w += tw;
                    content_h = @max(content_h, m.line_height);
                }
                const pad = b.padding;
                const w_out: f32 = @max(@as(f32, @floatFromInt(b.min_width)), content_w + @as(f32, @floatFromInt(pad.left + pad.right)));
                const h_out: f32 = @max(@as(f32, @floatFromInt(b.min_height)), content_h + @as(f32, @floatFromInt(pad.top + pad.bottom)));
                return .{ .w = w_out, .h = h_out };
            },
            .CanvasPanel => |*cp| {
                var mw: f32 = 0;
                var mh: f32 = 0;
                for (cp.children) |*c| {
                    const s2 = try self.intrinsicSize(c);
                    mw = @max(mw, s2.w);
                    mh = @max(mh, s2.h);
                }
                return .{ .w = mw, .h = mh };
            },
            .VerticalBox => |*vb| return try self.boxIntrinsic(vb.children, vb.spacing, true),
            .HorizontalBox => |*hb| return try self.boxIntrinsic(hb.children, hb.spacing, false),
            .Grid => |*g| return try self.gridIntrinsic(g),
            .StackPanel => |*sp| {
                var mw: f32 = 0;
                var mh: f32 = 0;
                for (sp.children) |*c| {
                    const s2 = try self.intrinsicSize(c);
                    mw = @max(mw, s2.w);
                    mh = @max(mh, s2.h);
                }
                return .{ .w = mw, .h = mh };
            },
        }
    }

    fn boxIntrinsic(self: *UiRenderer, children: []const registry.Widget, spacing: i32, vertical: bool) anyerror!Size {
        var total_main: f32 = 0;
        var max_cross: f32 = 0;
        var count: usize = 0;
        for (children) |*c| {
            const s = try self.intrinsicSize(c);
            const f = flexOf(c);
            const ml: f32 = @floatFromInt(f.margin.left + f.margin.right);
            const mt: f32 = @floatFromInt(f.margin.top + f.margin.bottom);
            if (vertical) {
                total_main += s.h + mt;
                max_cross = @max(max_cross, s.w + ml);
            } else {
                total_main += s.w + ml;
                max_cross = @max(max_cross, s.h + mt);
            }
            count += 1;
        }
        if (count > 1) total_main += @as(f32, @floatFromInt(spacing)) * @as(f32, @floatFromInt(count - 1));
        return if (vertical) .{ .w = max_cross, .h = total_main } else .{ .w = total_main, .h = max_cross };
    }

    fn gridIntrinsic(self: *UiRenderer, g: *const registry.Grid) anyerror!Size {
        var mw: f32 = 0;
        var mh: f32 = 0;
        for (g.children) |*c| {
            const s = try self.intrinsicSize(c);
            mw = @max(mw, s.w);
            mh = @max(mh, s.h);
        }
        const cols: i32 = @max(g.columns, 1);
        const n: i32 = @intCast(g.children.len);
        const rows: i32 = if (g.rows > 0) g.rows else @max(@divTrunc(n + cols - 1, cols), 1);
        const w_total = @as(f32, @floatFromInt(cols)) * mw + @as(f32, @floatFromInt(g.column_gap * (cols - 1)));
        const h_total = @as(f32, @floatFromInt(rows)) * mh + @as(f32, @floatFromInt(g.row_gap * (rows - 1)));
        return .{ .w = w_total, .h = h_total };
    }

    // ============================ 裁剪 ============================

    fn intersectClip(a: Clip, b: Rect) Clip {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        if (x1 <= x0 or y1 <= y0) return .{ .x = x0, .y = y0, .w = 0, .h = 0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    fn pushClip(self: *UiRenderer, rect: Rect, parent_clip: u32) !u32 {
        // 相对当前目标(主/层)原点
        const local = Rect{
            .x = rect.x - self.clip_origin.x,
            .y = rect.y - self.clip_origin.y,
            .w = rect.w,
            .h = rect.h,
        };
        const parent: Clip = if (parent_clip > 0) self.clips.items[parent_clip - 1] else .{ .x = 0, .y = 0, .w = self.pt_w, .h = self.pt_h };
        const merged = intersectClip(parent, local);
        try self.clips.append(self.allocator, merged);
        return @intCast(self.clips.items.len);
    }

    // ============================ 离屏层 ============================

    fn beginLayer(self: *UiRenderer, rect: Rect, clip: u32) !void {
        const wpx: u32 = @max(@as(u32, @intFromFloat(@ceil(rect.w * self.scale))), 1);
        const hpx: u32 = @max(@as(u32, @intFromFloat(@ceil(rect.h * self.scale))), 1);
        const tex = try self.getOffscreen(wpx, hpx);
        try self.layers.append(self.allocator, .{
            .tex = tex.id,
            .rect = rect,
            .opacity = 1.0,
            .first = @intCast(self.vertices.items.len),
            .count = 0,
        });
        self.cur_layer = self.layers.items.len - 1;
        self.clip_origin = .{ .x = rect.x, .y = rect.y, .w = 0, .h = 0 };
        // 层内基础裁剪 = 层矩形 ∩ 外层裁剪(相对层原点)
        const outer: Clip = if (clip > 0) self.clips.items[clip - 1] else .{ .x = 0, .y = 0, .w = self.pt_w, .h = self.pt_h };
        const base = intersectClip(.{ .x = outer.x - rect.x, .y = outer.y - rect.y, .w = outer.w, .h = outer.h }, .{ .x = 0, .y = 0, .w = rect.w, .h = rect.h });
        try self.clips.append(self.allocator, base);
        self.cur_layer_base = @intCast(self.clips.items.len);
    }

    fn endLayer(self: *UiRenderer, opacity: f32, clip: u32) !void {
        const li = self.cur_layer orelse return;
        const layer = &self.layers.items[li];
        layer.count = @intCast(self.vertices.items.len - layer.first);
        layer.opacity = opacity;
        self.cur_layer = null;
        self.cur_layer_base = 0;
        self.clip_origin = .{};
        const color = [4]u8{ 255, 255, 255, @intFromFloat(@max(0, @min(255, opacity * 255.0))) };
        try self.pushQuad(layer.tex, layer.rect, .{ 0, 0, 1, 1 }, color, .{ 0, 0, 0, -1 }, clip);
    }

    // ============================ 递归绘制 ============================

    fn drawPlaced(self: *UiRenderer, w: *registry.Widget, parent: Rect, clip: u32) anyerror!void {
        const intrinsic = try self.intrinsicSize(w);
        const rect = placeWidget(w, parent, intrinsic);
        try self.drawNode(w, rect, clip);
    }

    fn drawNode(self: *UiRenderer, w: *registry.Widget, rect: Rect, clip: u32) anyerror!void {
        switch (w.*) {
            .TextBlock => |*t| try self.drawTextBlock(t, rect, clip),
            .Image => |*im| try self.drawImage(im, rect, clip),
            .Button => |*b| try self.drawButton(b, rect, clip),
            .CanvasPanel => |*cp| {
                const use_layer = cp.opacity < 1.0 and cp.opacity >= 0.0;
                if (use_layer) try self.beginLayer(rect, clip);
                const base_clip = if (use_layer) self.cur_layer_base else clip;
                if (cp.background_top.a > 0) {
                    try self.drawGradient(rect, colorOf(cp.background_top, 1), colorOf(cp.background_bottom, 1), base_clip);
                }
                var child_clip: u32 = base_clip;
                if (cp.clip_children) {
                    child_clip = try self.pushClip(rect, base_clip);
                }
                for (cp.children) |*c| {
                    try self.drawPlaced(c, rect, child_clip);
                }
                if (use_layer) try self.endLayer(cp.opacity, clip);
            },
            .VerticalBox => |*vb| try self.drawBox(vb.children, rect, vb.spacing, vb.justify, vb.@"align", true, clip),
            .HorizontalBox => |*hb| try self.drawBox(hb.children, rect, hb.spacing, hb.justify, hb.@"align", false, clip),
            .Grid => |*g| try self.drawGrid(g, rect, clip),
            .StackPanel => |*sp| try self.drawStack(sp, rect, clip),
        }
    }

    fn drawTextBlock(self: *UiRenderer, t: *const registry.TextBlock, rect: Rect, clip: u32) anyerror!void {
        if (t.background_color.a > 0) {
            try self.drawRect(rect, colorOf(t.background_color, 1), clip);
        }
        if (t.text.len == 0) return;

        const size_pt: f32 = @floatFromInt(t.font_size);
        var runs: std.ArrayListUnmanaged(GlyphRun) = .empty;
        defer runs.deinit(self.allocator);
        try self.buildRuns(t.text, size_pt, t.font_weight, &runs);

        var lines: std.ArrayListUnmanaged([2]usize) = .empty;
        defer lines.deinit(self.allocator);
        if (t.word_wrap and rect.w > 0) {
            try wrapLines(self.allocator, runs.items, rect.w, &lines);
        } else {
            try lines.append(self.allocator, .{ 0, runs.items.len });
        }
        if (t.max_lines > 0 and lines.items.len > t.max_lines) {
            lines.shrinkRetainingCapacity(@intCast(t.max_lines));
        }

        const m = self.lineMetricsPt(t.font_weight, size_pt);
        const line_h = m.line_height + @as(f32, @floatFromInt(t.line_spacing));
        const block_h = line_h * @as(f32, @floatFromInt(lines.items.len));

        // 垂直对齐
        var base_y = rect.y + m.ascent;
        switch (t.vertical_alignment) {
            .Top, .Fill => {},
            .Center => base_y += (rect.h - block_h) * 0.5,
            .Bottom => base_y += rect.h - block_h,
        }

        const px: i32 = @intFromFloat(@max(@round(size_pt * self.scale), 6.0));
        const color = colorOf(t.font_color, t.opacity);

        for (lines.items) |line| {
            // 该行超出 rect 底部则截断(overflow Clip/Ellipsis 的简化)
            if (base_y - m.ascent > rect.y + rect.h) break;
            // 行宽(水平对齐)
            var line_w: f32 = 0;
            for (runs.items[line[0]..line[1]]) |r| line_w += r.advance;
            var pen_x = rect.x;
            switch (t.horizontal_alignment) {
                .Start, .Fill, .Justify => {},
                .Center => pen_x += (rect.w - line_w) * 0.5,
                .End => pen_x += rect.w - line_w,
            }
            for (runs.items[line[0]..line[1]]) |r| {
                const g = self.atlas.get(&self.fonts, t.font_weight, px, r.cp) orelse {
                    pen_x += r.advance;
                    continue;
                };
                const gr = Rect{
                    .x = pen_x + @as(f32, @floatFromInt(g.left)) / self.scale,
                    .y = base_y - @as(f32, @floatFromInt(g.top)) / self.scale,
                    .w = @as(f32, @floatFromInt(g.width)) / self.scale,
                    .h = @as(f32, @floatFromInt(g.height)) / self.scale,
                };
                try self.pushQuad(self.atlas.tex, gr, .{ g.u0, g.v0, g.u1, g.v1 }, color, .{ 0, 0, 0, -1 }, clip);
                pen_x += r.advance;
            }
            base_y += line_h;
        }
    }

    fn drawImage(self: *UiRenderer, im: *const registry.Image, rect: Rect, clip: u32) anyerror!void {
        if (im.source.len == 0) return;
        const info = try self.getImage(im.source, im.white_transparent);
        const color = colorOf(im.tint, im.opacity);

        if (im.nine_patch.left != 0 or im.nine_patch.top != 0 or im.nine_patch.right != 0 or im.nine_patch.bottom != 0) {
            try self.drawNinePatch(info, rect, im.nine_patch, color, clip);
            return;
        }

        const iw: f32 = @as(f32, @floatFromInt(info.width)) / self.scale;
        const ih: f32 = @as(f32, @floatFromInt(info.height)) / self.scale;
        var dest = rect;
        const ax = im.fit_anchor[0];
        const ay = im.fit_anchor[1];
        switch (im.fit) {
            .Stretch => {},
            .Contain => {
                const s = @min(rect.w / iw, rect.h / ih);
                dest = .{ .x = rect.x + (rect.w - iw * s) * ax, .y = rect.y + (rect.h - ih * s) * ay, .w = iw * s, .h = ih * s };
            },
            .Cover => {
                const s = @max(rect.w / iw, rect.h / ih);
                dest = .{ .x = rect.x + (rect.w - iw * s) * ax, .y = rect.y + (rect.h - ih * s) * ay, .w = iw * s, .h = ih * s };
            },
            .None => {
                dest = .{ .x = rect.x + (rect.w - iw) * ax, .y = rect.y + (rect.h - ih) * ay, .w = iw, .h = ih };
            },
        }
        try self.drawTex(info, dest, .{ 0, 0, 1, 1 }, color, clip);
    }

    /// 九宫格: insets 单位点; 四角保持 inset 尺寸, 边/心拉伸。
    fn drawNinePatch(self: *UiRenderer, info: TexInfo, rect: Rect, insets: registry.Insets, color: [4]u8, clip: u32) anyerror!void {
        const tw: f32 = @floatFromInt(info.width);
        const th: f32 = @floatFromInt(info.height);
        const l: f32 = @min(@as(f32, @floatFromInt(insets.left)), rect.w * 0.5);
        const r: f32 = @min(@as(f32, @floatFromInt(insets.right)), rect.w * 0.5);
        const t: f32 = @min(@as(f32, @floatFromInt(insets.top)), rect.h * 0.5);
        const b: f32 = @min(@as(f32, @floatFromInt(insets.bottom)), rect.h * 0.5);
        const xs = [_]f32{ rect.x, rect.x + l, rect.x + rect.w - r, rect.x + rect.w };
        const ys = [_]f32{ rect.y, rect.y + t, rect.y + rect.h - b, rect.y + rect.h };
        const uu0: f32 = 0;
        const uu1: f32 = l * self.scale / tw;
        const uu2: f32 = 1.0 - r * self.scale / tw;
        const uu3: f32 = 1.0;
        const vv0: f32 = 0;
        const vv1: f32 = t * self.scale / th;
        const vv2: f32 = 1.0 - b * self.scale / th;
        const vv3: f32 = 1.0;
        const us = [_]f32{ uu0, uu1, uu2, uu3 };
        const vs = [_]f32{ vv0, vv1, vv2, vv3 };
        var cy: usize = 0;
        while (cy < 3) : (cy += 1) {
            var cx: usize = 0;
            while (cx < 3) : (cx += 1) {
                const dst = Rect{ .x = xs[cx], .y = ys[cy], .w = xs[cx + 1] - xs[cx], .h = ys[cy + 1] - ys[cy] };
                try self.drawTex(info, dst, .{ us[cx], vs[cy], us[cx + 1], vs[cy + 1] }, color, clip);
            }
        }
    }

    fn drawButton(self: *UiRenderer, b: *const registry.Button, rect: Rect, clip: u32) anyerror!void {
        const me: usize = @intFromPtr(b);
        const is_pressed = self.pressed != 0 and self.pressed == me;
        const is_hovered = self.hovered != 0 and self.hovered == me;

        var bg = b.background_color;
        if (is_pressed) {
            bg = if (b.pressed_background_color.a > 0) b.pressed_background_color else shade(bg, 0.88);
        } else if (is_hovered) {
            bg = if (b.hover_background_color.a > 0) b.hover_background_color else shade(bg, 1.06);
        }
        const bg_color = colorOf(bg, b.opacity);

        // 阴影
        if (b.shadow_radius > 0) {
            try self.drawShadow(
                .{ .x = rect.x + b.shadow_offset[0], .y = rect.y + b.shadow_offset[1], .w = rect.w, .h = rect.h },
                @floatFromInt(b.shadow_radius),
                12,
                colorOf(b.shadow_color, b.opacity),
                clip,
            );
        }
        if (bg.a > 0 or is_hovered or is_pressed) {
            try self.drawRounded(rect, @floatFromInt(b.corner_radius), 0, bg_color, clip);
        }

        // 内容: 图标 + 文本 组居中
        var has_text = false;
        var text_w: f32 = 0;
        var text_h: f32 = 0;
        var group_w: f32 = 0;
        var group_h: f32 = 0;
        const icon_size: f32 = if (b.icon_size > 0) @floatFromInt(b.icon_size) else @round(@as(f32, @floatFromInt(b.font_size)) * 1.1);
        const icon_w: f32 = icon_size;
        const icon_h: f32 = icon_size * 0.8;
        if (b.icon.len > 0) {
            group_w += icon_w;
            group_h = @max(group_h, icon_h);
        }
        if (b.text.len > 0) {
            var runs: std.ArrayListUnmanaged(GlyphRun) = .empty;
            defer runs.deinit(self.allocator);
            self.buildRuns(b.text, @floatFromInt(b.font_size), b.font_weight, &runs) catch {};
            for (runs.items) |r| text_w += r.advance;
            const m = self.lineMetricsPt(b.font_weight, @floatFromInt(b.font_size));
            text_h = m.line_height;
            if (b.icon.len > 0) group_w += 12;
            group_w += text_w;
            group_h = @max(group_h, text_h);
            has_text = true;
        }
        const gx = rect.x + (rect.w - group_w) * 0.5;
        const gy = rect.y + (rect.h - group_h) * 0.5;
        const text_color = colorOf(b.text_color, b.opacity);
        var cursor_x = gx;
        if (b.icon.len > 0) {
            try self.drawFolderIcon(.{ .x = cursor_x, .y = gy + (group_h - icon_h) * 0.5, .w = icon_w, .h = icon_h }, text_color, clip);
            cursor_x += icon_w + 12;
        }
        if (has_text) {
            try self.drawTextRun(b.text, @floatFromInt(b.font_size), b.font_weight, .{ .x = cursor_x, .y = gy + (group_h - text_h) * 0.5 }, text_color, clip);
        }

        if (b.on_click.len > 0) {
            try self.hit.append(self.allocator, .{ .window = self.cur_window, .rect = rect, .handler = b.on_click, .widget = me });
        }
    }

    /// 单行文本绘制(不做对齐/换行, 起点即左上角)。
    fn drawTextRun(self: *UiRenderer, text: []const u8, size_pt: f32, weight: i32, origin: Rect, color: [4]u8, clip: u32) anyerror!void {
        var runs: std.ArrayListUnmanaged(GlyphRun) = .empty;
        defer runs.deinit(self.allocator);
        try self.buildRuns(text, size_pt, weight, &runs);
        const m = self.lineMetricsPt(weight, size_pt);
        const px: i32 = @intFromFloat(@max(@round(size_pt * self.scale), 6.0));
        var pen_x = origin.x;
        const base_y = origin.y + m.ascent;
        for (runs.items) |r| {
            const g = self.atlas.get(&self.fonts, weight, px, r.cp) orelse {
                pen_x += r.advance;
                continue;
            };
            const gr = Rect{
                .x = pen_x + @as(f32, @floatFromInt(g.left)) / self.scale,
                .y = base_y - @as(f32, @floatFromInt(g.top)) / self.scale,
                .w = @as(f32, @floatFromInt(g.width)) / self.scale,
                .h = @as(f32, @floatFromInt(g.height)) / self.scale,
            };
            try self.pushQuad(self.atlas.tex, gr, .{ g.u0, g.v0, g.u1, g.v1 }, color, .{ 0, 0, 0, -1 }, clip);
            pen_x += r.advance;
        }
    }

    fn drawBox(
        self: *UiRenderer,
        children: []registry.Widget,
        rect: Rect,
        spacing: i32,
        justify: registry.Justify,
        cross_align: registry.Align,
        vertical: bool,
        clip: u32,
    ) anyerror!void {
        const n = children.len;
        if (n == 0) return;

        var sizes = try self.allocator.alloc(Size, n);
        defer self.allocator.free(sizes);
        var flexs = try self.allocator.alloc(registry.FlexibleSlot, n);
        defer self.allocator.free(flexs);
        var mains = try self.allocator.alloc(f32, n);
        defer self.allocator.free(mains);

        var sum_main: f32 = 0;
        var total_grow: f32 = 0;
        const spacing_f: f32 = @floatFromInt(spacing);
        for (children, 0..) |*c, i| {
            sizes[i] = try self.intrinsicSize(c);
            flexs[i] = flexOf(c);
            const f = flexs[i];
            const main_intrinsic: f32 = if (vertical)
                sizes[i].h + @as(f32, @floatFromInt(f.margin.top + f.margin.bottom))
            else
                sizes[i].w + @as(f32, @floatFromInt(f.margin.left + f.margin.right));
            const basis: f32 = if (f.flex_basis > 0) f.flex_basis + (main_intrinsic - if (vertical) sizes[i].h else sizes[i].w) else main_intrinsic;
            mains[i] = basis;
            sum_main += basis;
            total_grow += f.flex_grow;
        }
        const avail_main: f32 = if (vertical) rect.h else rect.w;
        const gaps: f32 = if (n > 1) spacing_f * @as(f32, @floatFromInt(n - 1)) else 0;
        var leftover: f32 = avail_main - sum_main - gaps;

        if (leftover > 0 and total_grow > 0) {
            for (flexs, 0..) |f, i| {
                mains[i] += leftover * (f.flex_grow / total_grow);
            }
            leftover = 0;
        }

        var cursor: f32 = switch (justify) {
            .Start, .SpaceBetween, .SpaceAround => if (vertical) rect.y else rect.x,
            .Center => (if (vertical) rect.y else rect.x) + leftover * 0.5,
            .End => (if (vertical) rect.y else rect.x) + leftover,
        };
        var step_extra: f32 = 0;
        if (leftover > 0) {
            switch (justify) {
                .SpaceBetween => if (n > 1) {
                    step_extra = leftover / @as(f32, @floatFromInt(n - 1));
                },
                .SpaceAround => {
                    step_extra = leftover / @as(f32, @floatFromInt(n));
                    cursor += step_extra * 0.5;
                },
                else => {},
            }
        }

        for (children, 0..) |*c, i| {
            const f = flexs[i];
            const ml: f32 = @floatFromInt(f.margin.left);
            const mr: f32 = @floatFromInt(f.margin.right);
            const mt: f32 = @floatFromInt(f.margin.top);
            const mb: f32 = @floatFromInt(f.margin.bottom);

            var child_rect = Rect{};
            if (vertical) {
                const h = mains[i] - mt - mb;
                const y = cursor + mt;
                const avail_cross = rect.w - ml - mr;
                const child_align = crossAxis(cross_align, f.align_self);
                var w_w: f32 = sizes[i].w;
                var x_pos: f32 = rect.x + ml;
                if (child_align == .Stretch) {
                    w_w = avail_cross;
                } else {
                    x_pos = rect.x + ml + switch (child_align) {
                        .Start => 0,
                        .Center => (avail_cross - w_w) * 0.5,
                        .End => avail_cross - w_w,
                        .Stretch => 0,
                    };
                }
                child_rect = .{ .x = x_pos, .y = y, .w = w_w, .h = h };
            } else {
                const w_c = mains[i] - ml - mr;
                const x = cursor + ml;
                const avail_cross = rect.h - mt - mb;
                const child_align = crossAxis(cross_align, f.align_self);
                var h_h: f32 = sizes[i].h;
                var y_pos: f32 = rect.y + mt;
                if (child_align == .Stretch) {
                    h_h = avail_cross;
                } else {
                    y_pos = rect.y + mt + switch (child_align) {
                        .Start => 0,
                        .Center => (avail_cross - h_h) * 0.5,
                        .End => avail_cross - h_h,
                        .Stretch => 0,
                    };
                }
                child_rect = .{ .x = x, .y = y_pos, .w = w_c, .h = h_h };
            }
            try self.drawNode(c, child_rect, clip);
            cursor += mains[i] + spacing_f + step_extra;
        }
    }

    fn crossAxis(parent: registry.Align, self_align: registry.AlignSelf) registry.Align {
        return switch (self_align) {
            .Auto => parent,
            .Start => .Start,
            .Center => .Center,
            .End => .End,
            .Stretch => .Stretch,
        };
    }

    fn drawGrid(self: *UiRenderer, g: *const registry.Grid, rect: Rect, clip: u32) anyerror!void {
        const n = g.children.len;
        if (n == 0) return;
        const cols: usize = @intCast(@max(g.columns, 1));
        const rows: usize = if (g.rows > 0) @intCast(g.rows) else @intCast(@divTrunc(n + cols - 1, cols));
        const cell_w = (rect.w - @as(f32, @floatFromInt(g.column_gap)) * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols));
        const cell_h = (rect.h - @as(f32, @floatFromInt(g.row_gap)) * @as(f32, @floatFromInt(rows - 1))) / @as(f32, @floatFromInt(rows));

        for (g.children, 0..) |*c, i| {
            const gs = gridSlotOf(c);
            const use_explicit = gs.row > 0 or gs.column > 0;
            const row: usize = if (use_explicit) @intCast(gs.row) else i / cols;
            const col: usize = if (use_explicit) @intCast(gs.column) else i % cols;
            const span_w: usize = @intCast(@max(gs.column_span, 1));
            const span_h: usize = @intCast(@max(gs.row_span, 1));
            const cell_rect = Rect{
                .x = rect.x + @as(f32, @floatFromInt(col)) * (cell_w + @as(f32, @floatFromInt(g.column_gap))),
                .y = rect.y + @as(f32, @floatFromInt(row)) * (cell_h + @as(f32, @floatFromInt(g.row_gap))),
                .w = cell_w * @as(f32, @floatFromInt(span_w)) + @as(f32, @floatFromInt(g.column_gap)) * @as(f32, @floatFromInt(span_w - 1)),
                .h = cell_h * @as(f32, @floatFromInt(span_h)) + @as(f32, @floatFromInt(g.row_gap)) * @as(f32, @floatFromInt(span_h - 1)),
            };
            const intrinsic = try self.intrinsicSize(c);
            if (g.@"align" == .Stretch) {
                try self.drawNode(c, cell_rect, clip);
            } else {
                const dw = @min(intrinsic.w, cell_rect.w);
                const dh = @min(intrinsic.h, cell_rect.h);
                const ox = switch (g.@"align") {
                    .Start => 0,
                    .Center => (cell_rect.w - dw) * 0.5,
                    .End => cell_rect.w - dw,
                    .Stretch => 0,
                };
                const oy = switch (g.@"align") {
                    .Start => 0,
                    .Center => (cell_rect.h - dh) * 0.5,
                    .End => cell_rect.h - dh,
                    .Stretch => 0,
                };
                try self.drawNode(c, .{ .x = cell_rect.x + ox, .y = cell_rect.y + oy, .w = dw, .h = dh }, clip);
            }
        }
    }

    fn drawStack(self: *UiRenderer, sp: *const registry.StackPanel, rect: Rect, clip: u32) anyerror!void {
        // 按 zorder 排序(稳定: zorder 相同保持 JSON 顺序)
        var idx = try self.allocator.alloc(usize, sp.children.len);
        defer self.allocator.free(idx);
        for (idx, 0..) |*v, i| v.* = i;
        const slots = try self.allocator.alloc(registry.StackSlot, sp.children.len);
        defer self.allocator.free(slots);
        for (sp.children, 0..) |*c, i| slots[i] = stackSlotOf(c);
        // 插入排序(小数组)
        var i: usize = 1;
        while (i < idx.len) : (i += 1) {
            const key = slots[idx[i]].zorder;
            var j: usize = i;
            while (j > 0 and slots[idx[j - 1]].zorder > key) : (j -= 1) {
                const tmp = idx[j];
                idx[j] = idx[j - 1];
                idx[j - 1] = tmp;
            }
        }
        for (idx) |ci| {
            const child = &sp.children[ci];
            const st = slots[ci];
            const intrinsic = try self.intrinsicSize(child);
            const w = if (intrinsic.w > 0) intrinsic.w else rect.w;
            const h = if (intrinsic.h > 0) intrinsic.h else rect.h;
            const x = rect.x + st.offset[0] - w * st.pivot[0];
            const y = rect.y + st.offset[1] - h * st.pivot[1];
            try self.drawNode(child, .{ .x = x, .y = y, .w = w, .h = h }, clip);
        }
    }
};

fn colorOf(c: registry.Rgba, opacity: f32) [4]u8 {
    const a: u8 = @intFromFloat(@max(0, @min(255, @as(f32, @floatFromInt(c.a)) * opacity)));
    return .{ c.r, c.g, c.b, a };
}

fn shade(c: registry.Rgba, factor: f32) registry.Rgba {
    return .{
        .r = @intFromFloat(@max(0, @min(255, @as(f32, @floatFromInt(c.r)) * factor))),
        .g = @intFromFloat(@max(0, @min(255, @as(f32, @floatFromInt(c.g)) * factor))),
        .b = @intFromFloat(@max(0, @min(255, @as(f32, @floatFromInt(c.b)) * factor))),
        .a = c.a,
    };
}

// ============================ CPU 形状生成 ============================

fn clamp01(v: f32) f32 {
    return @min(@max(v, 0.0), 1.0);
}

fn sdRoundBox(px: f32, py: f32, hx: f32, hy: f32, r: f32) f32 {
    const qx = @abs(px) - hx + r;
    const qy = @abs(py) - hy + r;
    const ox = @max(qx, 0);
    const oy = @max(qy, 0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) - r;
}

fn makeRoundedTexture(allocator: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 4);
    const hw: f32 = @as(f32, @floatFromInt(w)) * 0.5;
    const hh: f32 = @as(f32, @floatFromInt(h)) * 0.5;
    const r: f32 = @min(hw, hh) * 0.5;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5 - hw;
            const py: f32 = @as(f32, @floatFromInt(y)) + 0.5 - hh;
            const d = sdRoundBox(px, py, hw, hh, r);
            const cov = clamp01(0.5 - d);
            const idx = (@as(usize, y) * w + x) * 4;
            pixels[idx] = 255;
            pixels[idx + 1] = 255;
            pixels[idx + 2] = 255;
            pixels[idx + 3] = @intFromFloat(cov * 255.0);
        }
    }
    return pixels;
}

/// 阴影纹理: 圆角 SDF 覆盖 + 双通道盒式模糊。
fn makeShadowTexture(allocator: std.mem.Allocator, w: u32, h: u32, radius: f32, blur: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 4);
    const hw: f32 = @as(f32, @floatFromInt(w)) * 0.5;
    const hh: f32 = @as(f32, @floatFromInt(h)) * 0.5;
    const r: f32 = @min(radius, @min(hw, hh));
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5 - hw;
            const py: f32 = @as(f32, @floatFromInt(y)) + 0.5 - hh;
            const d = sdRoundBox(px, py, hw - @as(f32, @floatFromInt(blur)), hh - @as(f32, @floatFromInt(blur)), r);
            const cov = clamp01(0.5 - d);
            const idx = (@as(usize, y) * w + x) * 4;
            pixels[idx] = 255;
            pixels[idx + 1] = 255;
            pixels[idx + 2] = 255;
            pixels[idx + 3] = @intFromFloat(cov * 255.0);
        }
    }
    boxBlur(allocator, pixels, w, h, blur);
    boxBlur(allocator, pixels, w, h, blur);
    return pixels;
}

fn boxBlur(allocator: std.mem.Allocator, pixels: []u8, w: u32, h: u32, radius: u32) void {
    const tmp = allocator.alloc(u8, pixels.len) catch return;
    defer allocator.free(tmp);
    const rad: u32 = @max(radius, 1);
    // 水平
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            var acc: u32 = 0;
            var cnt: u32 = 0;
            var k: i64 = -@as(i64, @intCast(rad));
            while (k <= @as(i64, @intCast(rad))) : (k += 1) {
                const xx = @as(i64, @intCast(x)) + k;
                if (xx < 0 or xx >= w) continue;
                const idx = (@as(usize, y) * w + @as(usize, @intCast(xx))) * 4;
                acc += pixels[idx + 3];
                cnt += 1;
            }
            tmp[(@as(usize, y) * w + x) * 4 + 3] = @intCast(acc / cnt);
        }
    }
    // 垂直(写回)
    var x2: u32 = 0;
    while (x2 < w) : (x2 += 1) {
        var y2: u32 = 0;
        while (y2 < h) : (y2 += 1) {
            var acc: u32 = 0;
            var cnt: u32 = 0;
            var k: i64 = -@as(i64, @intCast(rad));
            while (k <= @as(i64, @intCast(rad))) : (k += 1) {
                const yy = @as(i64, @intCast(y2)) + k;
                if (yy < 0 or yy >= h) continue;
                const idx = (@as(usize, @intCast(yy)) * w + x2) * 4;
                acc += tmp[idx + 3];
                cnt += 1;
            }
            pixels[(@as(usize, y2) * w + x2) * 4 + 3] = @intCast(acc / cnt);
        }
    }
}

/// 文件夹图标(线框): 上左标签 + 主体圆角矩形的并集轮廓。
fn makeFolderIcon(allocator: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 4);
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const thick: f32 = @max(1.5, hf * 0.085);
    const body_cx = wf * 0.5;
    const body_cy = hf * 0.62;
    const body_hx = wf * 0.5;
    const body_hy = hf * 0.38;
    const tab_cx = wf * 0.23;
    const tab_cy = hf * 0.20;
    const tab_hx = wf * 0.23;
    const tab_hy = hf * 0.20;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5;
            const py: f32 = @as(f32, @floatFromInt(y)) + 0.5;
            const d_body = sdRoundBox(px - body_cx, py - body_cy, body_hx, body_hy, @max(1.0, hf * 0.14));
            const d_tab = sdRoundBox(px - tab_cx, py - tab_cy, tab_hx, tab_hy, @max(1.0, hf * 0.10));
            const d = @min(d_body, d_tab);
            const cov = clamp01(thick * 0.5 - @abs(d) + 0.5);
            const idx = (@as(usize, y) * w + x) * 4;
            pixels[idx] = 255;
            pixels[idx + 1] = 255;
            pixels[idx + 2] = 255;
            pixels[idx + 3] = @intFromFloat(cov * 255.0);
        }
    }
    return pixels;
}
