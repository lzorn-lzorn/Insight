//! 极简 JSON 解析器(infra 基础库): 源文本借用, 产出 refl.Value 树。
//!
//! - 字符串: 无转义时直接借用源切片; 含转义时分配解码副本(arena)。
//! - 数字: 整数 → Value.int(i64); 含小数点/指数 → Value.float(f64)。
//! - 结构数组(对象成员/数组元素)经 arena 分配; 字符串内容永不拷贝(借用源)。
//! - 不支持注释(设计期 JSONC 需先剥离注释再喂入)。
//!
//! 生命周期: 解析结果结构由 arena 持有(调用方统一释放);
//! 所有字符串借用源缓冲 —— 源缓冲必须比解析结果长寿。

const std = @import("std");
const refl = @import("reflect.zig");

pub const Error = error{
    InvalidJson,
    UnexpectedEnd,
    InvalidEscape,
    InvalidUtf8,
    InvalidNumber,
    OutOfMemory,
};

pub fn parse(arena: std.mem.Allocator, src: []const u8) Error!refl.Value {
    var p = Parser{ .arena = arena, .src = src };
    const v = try p.parseValue();
    p.skipWs();
    if (p.i != src.len) return error.InvalidJson;
    return v;
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    i: usize = 0,

    fn skipWs(self: *Parser) void {
        while (self.i < self.src.len) {
            switch (self.src[self.i]) {
                ' ', '\t', '\n', '\r' => self.i += 1,
                else => return,
            }
        }
    }

    fn peek(self: *Parser) ?u8 {
        if (self.i >= self.src.len) return null;
        return self.src[self.i];
    }

    fn parseValue(self: *Parser) Error!refl.Value {
        self.skipWs();
        const ch = self.peek() orelse return error.UnexpectedEnd;
        return switch (ch) {
            '{' => self.parseObject(),
            '[' => self.parseArray(),
            '"' => .{ .string = try self.parseString() },
            't' => blk: {
                try self.expectLiteral("true");
                break :blk .{ .bool = true };
            },
            'f' => blk: {
                try self.expectLiteral("false");
                break :blk .{ .bool = false };
            },
            'n' => blk: {
                try self.expectLiteral("null");
                break :blk .null;
            },
            else => self.parseNumber(),
        };
    }

    fn expectLiteral(self: *Parser, lit: []const u8) Error!void {
        if (self.i + lit.len > self.src.len) return error.UnexpectedEnd;
        if (!std.mem.eql(u8, self.src[self.i .. self.i + lit.len], lit)) return error.InvalidJson;
        self.i += lit.len;
    }

    fn parseObject(self: *Parser) Error!refl.Value {
        self.i += 1; // '{'
        var fields: std.ArrayListUnmanaged(refl.Value.Field) = .empty;
        self.skipWs();
        if (self.peek() == '}') {
            self.i += 1;
            return .{ .object = &.{} };
        }
        while (true) {
            self.skipWs();
            if (self.peek() != '"') return error.InvalidJson;
            const key = try self.parseString();
            self.skipWs();
            if (self.peek() != ':') return error.InvalidJson;
            self.i += 1;
            const val = try self.parseValue();
            try fields.append(self.arena, .{ .name = key, .value = val });
            self.skipWs();
            switch (self.peek() orelse return error.UnexpectedEnd) {
                ',' => self.i += 1,
                '}' => {
                    self.i += 1;
                    return .{ .object = try fields.toOwnedSlice(self.arena) };
                },
                else => return error.InvalidJson,
            }
        }
    }

    fn parseArray(self: *Parser) Error!refl.Value {
        self.i += 1; // '['
        var items: std.ArrayListUnmanaged(refl.Value) = .empty;
        self.skipWs();
        if (self.peek() == ']') {
            self.i += 1;
            return .{ .array = &.{} };
        }
        while (true) {
            const val = try self.parseValue();
            try items.append(self.arena, val);
            self.skipWs();
            switch (self.peek() orelse return error.UnexpectedEnd) {
                ',' => self.i += 1,
                ']' => {
                    self.i += 1;
                    return .{ .array = try items.toOwnedSlice(self.arena) };
                },
                else => return error.InvalidJson,
            }
        }
    }

    /// 返回借用或解码后的字符串(UTF-8)。
    fn parseString(self: *Parser) Error![]const u8 {
        self.i += 1; // '"'
        const start = self.i;
        var has_escape = false;
        while (self.i < self.src.len) {
            const ch = self.src[self.i];
            if (ch == '\\') {
                has_escape = true;
                self.i += 2; // 粗略跳过(解码时再严格处理)
                continue;
            }
            if (ch == '"') {
                const raw = self.src[start..self.i];
                self.i += 1;
                if (!has_escape) return raw;
                return self.unescape(raw);
            }
            self.i += 1;
        }
        return error.UnexpectedEnd;
    }

    fn unescape(self: *Parser, raw: []const u8) Error![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var j: usize = 0;
        while (j < raw.len) {
            if (raw[j] != '\\') {
                try out.append(self.arena, raw[j]);
                j += 1;
                continue;
            }
            j += 1;
            if (j >= raw.len) return error.InvalidEscape;
            switch (raw[j]) {
                '"' => try out.append(self.arena, '"'),
                '\\' => try out.append(self.arena, '\\'),
                '/' => try out.append(self.arena, '/'),
                'b' => try out.append(self.arena, 8),
                'f' => try out.append(self.arena, 12),
                'n' => try out.append(self.arena, '\n'),
                'r' => try out.append(self.arena, '\r'),
                't' => try out.append(self.arena, '\t'),
                'u' => {
                    if (j + 4 >= raw.len) return error.InvalidEscape;
                    const cp = std.fmt.parseInt(u21, raw[j + 1 .. j + 5], 16) catch return error.InvalidEscape;
                    j += 4;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf8;
                    try out.appendSlice(self.arena, buf[0..n]);
                },
                else => return error.InvalidEscape,
            }
            j += 1;
        }
        return out.toOwnedSlice(self.arena);
    }

    fn parseNumber(self: *Parser) Error!refl.Value {
        const start = self.i;
        while (self.i < self.src.len) {
            switch (self.src[self.i]) {
                '0'...'9', '-', '+', '.', 'e', 'E' => self.i += 1,
                else => break,
            }
        }
        const s = self.src[start..self.i];
        if (s.len == 0) return error.InvalidJson;
        if (std.mem.indexOfAny(u8, s, ".eE") == null) {
            return .{ .int = std.fmt.parseInt(i64, s, 10) catch return error.InvalidNumber };
        }
        return .{ .float = std.fmt.parseFloat(f64, s) catch return error.InvalidNumber };
    }
};

// ============================== 测试 ==============================

test "对象/数组/字符串/数字/布尔/null + 转义" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const v = try parse(arena.allocator(),
        \\{
        \\  "name": "main_window",
        \\  "size": [1280, 720],
        \\  "scale": 2.5,
        \\  "resizable": true,
        \\  "modal": false,
        \\  "note": null,
        \\  "path": "a\tb\u4e2d"
        \\}
    );
    try std.testing.expectEqualStrings("main_window", v.get("name").?.string);
    const size = v.get("size").?.array;
    try std.testing.expectEqual(@as(i64, 1280), size[0].int);
    try std.testing.expectEqual(@as(i64, 720), size[1].int);
    try std.testing.expectEqual(@as(f64, 2.5), v.get("scale").?.float);
    try std.testing.expect(v.get("resizable").?.bool == true);
    try std.testing.expect(v.get("modal").?.bool == false);
    try std.testing.expect(v.get("note").? == .null);
    // "a\tb中" = a TAB b 中(3 字节)
    const path = v.get("path").?.string;
    try std.testing.expectEqual(@as(usize, 6), path.len);
    try std.testing.expectEqual(@as(u8, 'a'), path[0]);
    try std.testing.expectEqual(@as(u8, 9), path[1]);
    try std.testing.expectEqual(@as(u8, 'b'), path[2]);
    try std.testing.expectEqualStrings("中", path[3..]);
}

test "非法输入报错" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.InvalidJson, parse(arena.allocator(), "{\"a\":}"));
    try std.testing.expectError(error.UnexpectedEnd, parse(arena.allocator(), "[1,2"));
    try std.testing.expectError(error.InvalidJson, parse(arena.allocator(), "nope"));
    try std.testing.expectError(error.InvalidEscape, parse(arena.allocator(), "\"\\x\""));
}
