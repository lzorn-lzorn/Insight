//! 文字栅格化(infra 基础库): FreeType 封装, 把 UTF-8 文本渲染成 RGBA8 位图
//! (白色字形 + 覆盖率 alpha), 供 UI 渲染层贴到纹理上并按颜色 tint。

const std = @import("std");
const ft = @import("freetype_bindings.zig");

pub const Error = error{
    FontInitFailed,
    FontFaceFailed,
    GlyphFailed,
    OutOfMemory,
};

pub const TextBitmap = struct {
    width: u32,
    height: u32,
    /// RGBA8(行主序, 左上原点): RGB=255, A=覆盖率。
    pixels: []u8,
};

/// 单字形 8-bit 覆盖率位图(字形图集用; buffer 为调用方分配)。
pub const GlyphBitmap = struct {
    width: u32,
    height: u32,
    pitch: u32,
    buffer: []u8,
    left: i32, // 相对笔尖的 X 偏移
    top: i32, // 相对基线的 Y 偏移
    advance: i32, // 笔尖前进量
};

pub const LineMetrics = struct {
    ascent: i32,
    descent: i32,
    line_height: i32,
};

const FontCandidate = struct {
    path: []const u8,
    face_index: c_long,
};

/// 字体候选(常规 / 粗体): 按平台排序 —— Windows 用系统自带微软雅黑/宋体/Segoe,
/// macOS 优先系统中文黑体, Linux 用 Noto CJK/DejaVu。
const regular_candidates = [_]FontCandidate{
    .{ .path = "C:/Windows/Fonts/msyh.ttc", .face_index = 0 }, // 微软雅黑(常规)
    .{ .path = "C:/Windows/Fonts/simhei.ttf", .face_index = 0 }, // 黑体
    .{ .path = "C:/Windows/Fonts/simsun.ttc", .face_index = 0 }, // 宋体
    .{ .path = "C:/Windows/Fonts/segoeui.ttf", .face_index = 0 }, // Segoe UI(纯西文兜底)
    .{ .path = "/System/Library/Fonts/Hiragino Sans GB.ttc", .face_index = 0 },
    .{ .path = "/System/Library/Fonts/STHeiti Medium.ttc", .face_index = 1 },
    .{ .path = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", .face_index = 0 },
    .{ .path = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", .face_index = 0 },
};
const bold_candidates = [_]FontCandidate{
    .{ .path = "C:/Windows/Fonts/msyhbd.ttc", .face_index = 0 }, // 微软雅黑(粗体)
    .{ .path = "C:/Windows/Fonts/simhei.ttf", .face_index = 0 },
    .{ .path = "C:/Windows/Fonts/segoeuib.ttf", .face_index = 0 },
    .{ .path = "/System/Library/Fonts/Hiragino Sans GB.ttc", .face_index = 2 },
    .{ .path = "/System/Library/Fonts/STHeiti Medium.ttc", .face_index = 1 },
    .{ .path = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc", .face_index = 0 },
    .{ .path = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", .face_index = 0 },
};

pub const FontSet = struct {
    allocator: std.mem.Allocator,
    lib: ft.FT_Library,
    faces: [2]ft.FT_Face, // 0 = 常规, 1 = 粗体
    face_data: [2][]u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !FontSet {
        var lib: ft.FT_Library = null;
        if (ft.FT_Init_FreeType(&lib) != 0) return error.FontInitFailed;

        var faces: [2]ft.FT_Face = .{ null, null };
        var face_data: [2][]u8 = .{ &.{}, &.{} };
        errdefer {
            for (faces) |f| {
                if (f != null) _ = ft.FT_Done_Face(f);
            }
            for (face_data) |d| {
                if (d.len > 0) allocator.free(d);
            }
            _ = ft.FT_Done_FreeType(lib);
        }

        const reg = try loadFirst(allocator, io, lib, &regular_candidates);
        faces[0] = reg.face;
        face_data[0] = reg.data;
        // 粗体: 粗体文件不可用时回退常规文件(重新加载, 两个 face 生命周期独立)。
        const bold = loadFirst(allocator, io, lib, &bold_candidates) catch
            try loadFirst(allocator, io, lib, &regular_candidates);
        faces[1] = bold.face;
        face_data[1] = bold.data;

        return .{ .allocator = allocator, .lib = lib, .faces = faces, .face_data = face_data };
    }

    pub fn deinit(self: *FontSet) void {
        for (self.faces) |f| {
            if (f != null) _ = ft.FT_Done_Face(f);
        }
        for (self.face_data) |d| {
            if (d.len > 0) self.allocator.free(d);
        }
        if (self.lib != null) _ = ft.FT_Done_FreeType(self.lib);
    }

    /// 按字重选 face(>=600 粗体)。
    pub fn faceIndex(weight: i32) u32 {
        return if (weight >= 600) 1 else 0;
    }

    /// 字形是否存在(回退判断用)。
    pub fn charIndex(self: *FontSet, face_idx: u32, cp: u21) u32 {
        const face = self.faces[face_idx];
        if (face == null) return 0;
        return ft.FT_Get_Char_Index(face, cp);
    }

    /// 行度量(ascender/descender 换算像素)。
    pub fn lineMetrics(self: *FontSet, face_idx: u32, pixel_size: i32) LineMetrics {
        const face = self.faces[face_idx];
        if (face == null or ft.FT_Set_Pixel_Sizes(face, 0, @intCast(pixel_size)) != 0) {
            return .{ .ascent = pixel_size, .descent = 0, .line_height = pixel_size };
        }
        const m = face.*.size.*.metrics;
        const ascent: i32 = @intCast(m.ascender >> 6);
        const descent: i32 = @intCast(m.descender >> 6);
        return .{ .ascent = ascent, .descent = descent, .line_height = ascent - descent };
    }

    /// 栅格化单字形(FT_LOAD_RENDER, 8-bit 灰度)。buffer 长度 >= width*pitch。
    /// 返回 null 表示字形不存在或失败。
    pub fn rasterizeGlyph(self: *FontSet, face_idx: u32, cp: u21, pixel_size: i32, allocator: std.mem.Allocator) ?GlyphBitmap {
        const face = self.faces[face_idx];
        if (face == null) return null;
        if (ft.FT_Set_Pixel_Sizes(face, 0, @intCast(pixel_size)) != 0) return null;
        const gi = ft.FT_Get_Char_Index(face, cp);
        if (gi == 0) return null;
        if (ft.FT_Load_Char(face, cp, ft.FT_LOAD_RENDER) != 0) return null;
        const slot = face.*.glyph;
        const bmp = slot.*.bitmap;
        const pitch: u32 = @intCast(@abs(bmp.pitch));
        const w: u32 = bmp.width;
        const h: u32 = bmp.rows;
        const buf = allocator.alloc(u8, @as(usize, pitch) * h) catch return null;
        if (bmp.buffer != null and w > 0 and h > 0) {
            const src: [*]const u8 = @ptrCast(bmp.buffer);
            var y: u32 = 0;
            while (y < h) : (y += 1) {
                const off: usize = @as(usize, y) * pitch;
                @memcpy(buf[off..][0..w], src[off..][0..w]);
            }
        } else {
            @memset(buf, 0);
        }
        return .{
            .width = w,
            .height = h,
            .pitch = pitch,
            .buffer = buf,
            .left = slot.*.bitmap_left,
            .top = slot.*.bitmap_top,
            .advance = @intCast(slot.*.advance.x >> 6),
        };
    }

    /// 渲染单行文本为位图(白色字形 + alpha)。weight >= 600 使用粗体 face。
    pub fn renderText(
        self: *FontSet,
        allocator: std.mem.Allocator,
        text: []const u8,
        pixel_size: i32,
        weight: i32,
    ) !TextBitmap {
        const face = self.faces[if (weight >= 600) 1 else 0];
        if (face == null) return error.FontFaceFailed;
        if (ft.FT_Set_Pixel_Sizes(face, 0, @intCast(pixel_size)) != 0) return error.GlyphFailed;

        const metrics = face.*.size.*.metrics;
        const ascent: i32 = @intCast(metrics.ascender >> 6);
        const descent: i32 = @intCast(metrics.descender >> 6);
        const line_h: i32 = ascent - descent;

        var view = std.unicode.Utf8View.init(text) catch return error.GlyphFailed;
        var it = view.iterator();

        // 第一遍: 求总 advance 宽度
        var total_w: i32 = 0;
        while (it.nextCodepoint()) |cp| {
            const gi = ft.FT_Get_Char_Index(face, cp);
            if (gi == 0) continue;
            if (ft.FT_Load_Char(face, cp, ft.FT_LOAD_RENDER) != 0) return error.GlyphFailed;
            const slot = face.*.glyph;
            total_w += @intCast(slot.*.advance.x >> 6);
        }

        const pad: i32 = 2;
        const out_w: usize = @intCast(@max(total_w, 1) + pad * 2);
        const out_h: usize = @intCast(line_h + pad * 2);
        const pixels = try allocator.alloc(u8, out_w * out_h * 4);
        @memset(pixels, 0);
        // 默认 alpha=0, rgb=255(白色字形)
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) {
            pixels[i] = 255;
            pixels[i + 1] = 255;
            pixels[i + 2] = 255;
            pixels[i + 3] = 0;
        }

        // 第二遍: 逐字形 blit
        var pen_x: i32 = pad;
        const baseline: i32 = pad + ascent;
        var it2 = view.iterator();
        while (it2.nextCodepoint()) |cp| {
            const gi = ft.FT_Get_Char_Index(face, cp);
            if (gi == 0) continue;
            if (ft.FT_Load_Char(face, cp, ft.FT_LOAD_RENDER) != 0) return error.GlyphFailed;
            const slot = face.*.glyph;
            const bmp = slot.*.bitmap;
            if (bmp.buffer != null and bmp.width > 0 and bmp.rows > 0) {
                const bw: i32 = @intCast(bmp.width);
                const bh: i32 = @intCast(bmp.rows);
                const pitch: i32 = bmp.pitch;
                const bx0: i32 = pen_x + slot.*.bitmap_left;
                const by0: i32 = baseline - slot.*.bitmap_top;
                var ry: i32 = 0;
                while (ry < bh) : (ry += 1) {
                    const dy = by0 + ry;
                    if (dy < 0 or dy >= @as(i32, @intCast(out_h))) continue;
                    var rx: i32 = 0;
                    while (rx < bw) : (rx += 1) {
                        const dx = bx0 + rx;
                        if (dx < 0 or dx >= @as(i32, @intCast(out_w))) continue;
                        const stride: usize = @intCast(@abs(pitch));
                        const src_idx: usize = @as(usize, @intCast(ry)) * stride + @as(usize, @intCast(rx));
                        const cov = bmp.buffer[src_idx];
                        if (cov == 0) continue;
                        // 不透明覆盖(字形通常不重叠); 若重叠取较大值
                        const dst = pixels[@as(usize, @intCast(dy)) * out_w * 4 + @as(usize, @intCast(dx)) * 4 + 3];
                        if (cov > dst) {
                            pixels[@as(usize, @intCast(dy)) * out_w * 4 + @as(usize, @intCast(dx)) * 4 + 3] = cov;
                        }
                    }
                }
            }
            pen_x += @intCast(slot.*.advance.x >> 6);
        }

        return .{ .width = @intCast(out_w), .height = @intCast(out_h), .pixels = pixels };
    }
};

const LoadedFont = struct { face: ft.FT_Face, data: []u8 };

fn loadFirst(
    allocator: std.mem.Allocator,
    io: std.Io,
    lib: ft.FT_Library,
    candidates: []const FontCandidate,
) !LoadedFont {
    for (candidates) |cand| {
        if (tryLoad(allocator, io, lib, cand.path, cand.face_index)) |f| return f;
    }
    // Windows 兜底: 系统盘不在 C: 时按 %WINDIR% 定位系统字体。
    if (@import("builtin").os.tag == .windows) {
        const environ: std.process.Environ = .{ .block = .{ .use_global = true } };
        const windir = std.process.Environ.getAlloc(environ, allocator, "WINDIR") catch null;
        defer if (windir) |w| allocator.free(w);
        if (windir) |w| {
            const names = [_][]const u8{ "msyh.ttc", "simhei.ttf", "msyhbd.ttc", "segoeui.ttf", "segoeuib.ttf" };
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            for (names) |name| {
                const p = std.fmt.bufPrint(&buf, "{s}/Fonts/{s}", .{ w, name }) catch continue;
                if (tryLoad(allocator, io, lib, p, 0)) |f| return f;
            }
        }
    }
    return error.FontFaceFailed;
}

fn tryLoad(
    allocator: std.mem.Allocator,
    io: std.Io,
    lib: ft.FT_Library,
    path: []const u8,
    face_index: c_long,
) ?LoadedFont {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 20)) catch return null;
    var face: ft.FT_Face = null;
    const err = ft.FT_New_Memory_Face(lib, data.ptr, @intCast(data.len), face_index, &face);
    if (err != 0) {
        allocator.free(data);
        return null;
    }
    return .{ .face = face, .data = data };
}
