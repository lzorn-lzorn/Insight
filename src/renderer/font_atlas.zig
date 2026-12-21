//! 字形图集(M2): FreeType 栅格化单字形 → R8 图集纹理, 按 (face, size, cp) 缓存。
//! 支持字重回退: 主 face 无该字形时切另一 face(符号/CJK 回退)。
//! 打包方式: 行式(shelf), 满时图集翻倍扩容(旧字形 UV 不变, 只增面积)。

const std = @import("std");
const platform = @import("../platform.zig");
const rhi = platform.generic.rhi;
const font = @import("../infra/font.zig");

pub const GlyphKey = struct { face: u32, size: i32, cp: u21 };

pub const Glyph = struct {
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    width: u32,
    height: u32,
    left: i32,
    top: i32,
    advance: i32,
};

pub const MAX_SIZE: u32 = 4096;

pub const FontAtlas = struct {
    allocator: std.mem.Allocator,
    device: *platform.Rhi,
    size: u32 = 1024,
    pixels: []u8, // R8 整图 CPU 缓冲
    tex: rhi.TextureId,
    cursor_x: u32 = 0,
    cursor_y: u32 = 0,
    row_h: u32 = 0,
    dirty: bool = false,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, Glyph) = .empty,

    pub fn init(allocator: std.mem.Allocator, device: *platform.Rhi) !FontAtlas {
        const pixels = try allocator.alloc(u8, 1024 * 1024);
        @memset(pixels, 0);
        const tex = try device.createTexture(.{
            .format = .r8_unorm,
            .usage = .sampler,
            .width = 1024,
            .height = 1024,
        });
        return .{
            .allocator = allocator,
            .device = device,
            .pixels = pixels,
            .tex = tex,
        };
    }

    pub fn deinit(self: *FontAtlas) void {
        self.glyphs.deinit(self.allocator);
        self.allocator.free(self.pixels);
        self.device.releaseTexture(self.tex);
    }

    /// 取字形(带字重回退); 不存在返回 null。新增字形会置 dirty。
    /// fonts 由调用方传入(UiRenderer 持有 FontSet, 避免图集保存指向局部变量的指针)。
    pub fn get(self: *FontAtlas, fonts: *font.FontSet, weight: i32, size: i32, cp: u21) ?Glyph {
        const f0 = font.FontSet.faceIndex(weight);
        var face: u32 = f0;
        if (fonts.charIndex(face, cp) == 0) face = 1 - f0;
        if (fonts.charIndex(face, cp) == 0) return null;

        const key = GlyphKey{ .face = face, .size = size, .cp = cp };
        if (self.glyphs.get(key)) |g| return g;

        const gb = fonts.rasterizeGlyph(face, cp, size, self.allocator) orelse return null;
        defer self.allocator.free(gb.buffer);

        // 打包(左右各留 1px 边避免线性采样渗色)
        const w = gb.width + 2;
        const h = gb.height + 2;
        if (self.cursor_x + w > self.size) {
            self.cursor_x = 0;
            self.cursor_y += self.row_h;
            self.row_h = 0;
        }
        if (self.cursor_y + h > self.size) {
            if (self.size >= MAX_SIZE) return null;
            self.grow();
        }

        const px = self.cursor_x + 1;
        const py = self.cursor_y + 1;
        if (gb.width > 0 and gb.height > 0) {
            var y: u32 = 0;
            while (y < gb.height) : (y += 1) {
                const src = gb.buffer[y * gb.pitch ..][0..gb.width];
                const dst = self.pixels[(py + y) * self.size + px ..][0..gb.width];
                @memcpy(dst, src);
            }
        }

        const fsize: f32 = @floatFromInt(self.size);
        const glyph = Glyph{
            .u0 = @as(f32, @floatFromInt(px)) / fsize,
            .v0 = @as(f32, @floatFromInt(py)) / fsize,
            .u1 = @as(f32, @floatFromInt(px + gb.width)) / fsize,
            .v1 = @as(f32, @floatFromInt(py + gb.height)) / fsize,
            .width = gb.width,
            .height = gb.height,
            .left = gb.left,
            .top = gb.top,
            .advance = gb.advance,
        };
        self.glyphs.put(self.allocator, key, glyph) catch return glyph;
        self.cursor_x += w;
        self.row_h = @max(self.row_h, h);
        self.dirty = true;
        return glyph;
    }

    fn grow(self: *FontAtlas) void {
        const new_size = self.size * 2;
        const new_pixels = self.allocator.alloc(u8, @as(usize, new_size) * new_size) catch return;
        @memset(new_pixels, 0);
        // 旧内容整体迁移(UV 不变, 因为字形位置未动)
        var y: u32 = 0;
        while (y < self.size) : (y += 1) {
            @memcpy(new_pixels[@as(usize, y) * new_size ..][0..self.size], self.pixels[@as(usize, y) * self.size ..][0..self.size]);
        }
        self.allocator.free(self.pixels);
        self.pixels = new_pixels;
        self.size = new_size;
    }

    /// 有新字形时返回 true(renderer 整图重传)。
    pub fn takeDirty(self: *FontAtlas) bool {
        const d = self.dirty;
        self.dirty = false;
        return d;
    }
};
