//! 极简 PNG 解码器(infra 基础库): 支持 8-bit RGB/RGBA、非隔行扫描。
//! 输出 RGBA8(行主序, 左上原点), 供纹理上传使用。使用 std.compress.flate 解 zlib 流。

const std = @import("std");
const flate = std.compress.flate;

pub const Error = error{
    InvalidPng,
    UnsupportedPng,
    BadFilter,
    Truncated,
    OutOfMemory,
};

pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8, // RGBA8: 4 字节/像素
};

fn be32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | @as(u32, b[3]);
}

fn paeth(a: i32, b: i32, c: i32) i32 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// 解码 PNG 为 RGBA8。调用方拥有返回的 pixels(用同一 allocator 释放)。
pub fn decode(allocator: std.mem.Allocator, data: []const u8) Error!Image {
    if (data.len < 8) return error.InvalidPng;
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    if (!std.mem.eql(u8, data[0..8], &sig)) return error.InvalidPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var color_type: u8 = 0;
    var got_ihdr = false;

    var idat: std.ArrayListUnmanaged(u8) = .empty;
    defer idat.deinit(allocator);

    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const len = be32(data[pos..][0..4]);
        const ctype = data[pos + 4 .. pos + 8];
        const cdata_start = pos + 8;
        const cdata_end = cdata_start + len;
        if (cdata_end + 4 > data.len) return error.Truncated;
        const cdata = data[cdata_start..cdata_end];

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (cdata.len < 13) return error.InvalidPng;
            width = be32(cdata[0..4]);
            height = be32(cdata[4..8]);
            const bit_depth = cdata[8];
            color_type = cdata[9];
            const compression = cdata[10];
            const filter = cdata[11];
            const interlace = cdata[12];
            if (bit_depth != 8 or compression != 0 or filter != 0 or interlace != 0) return error.UnsupportedPng;
            if (color_type != 6 and color_type != 2) return error.UnsupportedPng;
            got_ihdr = true;
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(allocator, cdata);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
        pos = cdata_end + 4; // skip CRC
    }
    if (!got_ihdr or width == 0 or height == 0) return error.InvalidPng;

    const channels: usize = if (color_type == 6) 4 else 3;
    const stride: usize = @as(usize, width) * channels;
    const expected: usize = (stride + 1) * height;

    var raw = try allocator.alloc(u8, expected);
    defer allocator.free(raw);
    {
        var reader = std.Io.Reader.fixed(idat.items);
        var window_buf: [flate.max_window_len]u8 = undefined;
        var decompress: flate.Decompress = .init(&reader, .zlib, &window_buf);
        decompress.reader.readSliceAll(raw) catch return error.Truncated;
    }

    // 反滤波(原地)
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row_start = y * (stride + 1);
        const filter_type = raw[row_start];
        const cur = raw[row_start + 1 .. row_start + 1 + stride];
        const prev: ?[]u8 = if (y > 0) raw[(y - 1) * (stride + 1) + 1 ..][0..stride] else null;
        switch (filter_type) {
            0 => {},
            1 => {
                var i: usize = channels;
                while (i < stride) : (i += 1) cur[i] = cur[i] +% cur[i - channels];
            },
            2 => {
                if (prev) |p| {
                    var i: usize = 0;
                    while (i < stride) : (i += 1) cur[i] = cur[i] +% p[i];
                }
            },
            3 => {
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const left: u8 = if (i >= channels) cur[i - channels] else 0;
                    const above: u8 = if (prev) |p| p[i] else 0;
                    cur[i] = cur[i] +% @as(u8, @intCast((@as(u16, left) + @as(u16, above)) / 2));
                }
            },
            4 => {
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const a: i32 = if (i >= channels) cur[i - channels] else 0;
                    const b: i32 = if (prev) |p| p[i] else 0;
                    const c: i32 = if (prev != null and i >= channels) prev.?[i - channels] else 0;
                    cur[i] = cur[i] +% @as(u8, @intCast(paeth(a, b, c)));
                }
            },
            else => return error.BadFilter,
        }
    }

    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    if (channels == 4) {
        var y2: usize = 0;
        while (y2 < height) : (y2 += 1) {
            const src_row = raw[y2 * (stride + 1) + 1 ..][0..stride];
            const dst_row = pixels[y2 * @as(usize, width) * 4 ..][0 .. @as(usize, width) * 4];
            @memcpy(dst_row, src_row);
        }
    } else {
        var y2: usize = 0;
        while (y2 < height) : (y2 += 1) {
            const src_row = raw[y2 * (stride + 1) + 1 ..][0..stride];
            const dst_base = y2 * @as(usize, width) * 4;
            var x: usize = 0;
            while (x < width) : (x += 1) {
                pixels[dst_base + x * 4 + 0] = src_row[x * 3 + 0];
                pixels[dst_base + x * 4 + 1] = src_row[x * 3 + 1];
                pixels[dst_base + x * 4 + 2] = src_row[x * 3 + 2];
                pixels[dst_base + x * 4 + 3] = 255;
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}
