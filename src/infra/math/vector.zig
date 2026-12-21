const std = @import("std");

pub fn Vector(comptime T: type, comptime len: usize) type {
    return struct {
        const Self = @This();

        pub const Scalar = T;
        pub const dim = len;

        v: @Vector(len, T),

        // ---------- 构造 ----------
        pub fn init(comptime vals: [len]T) Self {
            return .{ .v = vals };
        }
        pub fn splat(s: T) Self {
            return .{ .v = @splat(s) };
        }
        pub fn zero() Self {
            return splat(0);
        }
        pub fn one() Self {
            return splat(1);
        }

        // ---------- 索引 ----------
        pub fn get(self: Self, i: usize) T {
            return self.v[i];
        }
        pub fn set(self: *Self, i: usize, val: T) void {
            self.v[i] = val;
        }

        // ---------- 逐分量算术 ----------
        pub fn add(self: Self, o: Self) Self {
            return .{ .v = self.v + o.v };
        }
        pub fn sub(self: Self, o: Self) Self {
            return .{ .v = self.v - o.v };
        }
        pub fn mul(self: Self, o: Self) Self {
            return .{ .v = self.v * o.v };
        }
        pub fn div(self: Self, o: Self) Self {
            return .{ .v = self.v / o.v };
        }
        pub fn scale(self: Self, s: T) Self {
            return .{ .v = self.v * @as(@Vector(len, T), @splat(s)) };
        }
        pub fn neg(self: Self) Self {
            return .{ .v = -self.v };
        }

        // ---------- 内积 / 外积 ----------
        pub fn dot(self: Self, o: Self) T {
            return @reduce(.Add, self.v * o.v);
        }

        pub fn cross(self: Self, o: Self) Self {
            if (len != 3) @compileError("cross 仅支持 3D 向量");
            const a = self.v;
            const b = o.v;
            return .{ .v = @Vector(3, T){
                a[1] * b[2] - a[2] * b[1],
                a[2] * b[0] - a[0] * b[2],
                a[0] * b[1] - a[1] * b[0],
            } };
        }

        // ---------- 长度 / 归一化（仅浮点） ----------
        pub fn lengthSquared(self: Self) T {
            return self.dot(self);
        }
        pub fn length(self: Self) T {
            if (!isFloat(T)) @compileError("length 需要浮点类型");
            return @sqrt(self.lengthSquared());
        }
        pub fn normalize(self: Self) Self {
            if (!isFloat(T)) @compileError("normalize 需要浮点类型");
            const l = self.length();
            if (l == 0) return self;
            return self.scale(1.0 / l);
        }
        pub fn distance(self: Self, o: Self) T {
            return self.sub(o).length();
        }

        // ---------- 插值 / 反射 / 投影（浮点） ----------
        pub fn lerp(self: Self, o: Self, t: T) Self {
            return self.add(o.sub(self).scale(t));
        }
        pub fn reflect(self: Self, normal: Self) Self {
            // v - 2*(v·n)*n
            return self.sub(normal.scale(2 * self.dot(normal)));
        }
        pub fn project(self: Self, onto: Self) Self {
            // (v·u / u·u) * u
            const d = onto.lengthSquared();
            if (d == 0) return onto.zero();
            return onto.scale(self.dot(onto) / d);
        }

        // ---------- 比较 ----------
        pub fn eql(self: Self, o: Self) bool {
            return @reduce(.And, self.v == o.v);
        }
        pub fn approxEql(self: Self, o: Self, eps: T) bool {
            const diff = self.sub(o);
            return @reduce(.And, @abs(diff.v) <= @as(@Vector(len, T), @splat(eps)));
        }

        // ---------- 格式化 ----------
        pub fn format(
            self: Self,
            comptime fmt: []const u8,
            options: std.fmt.FormatOptions,
            writer: anytype,
        ) !void {
            _ = fmt;
            _ = options;
            try writer.writeAll("(");
            inline for (0..len) |i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{d}", .{self.v[i]});
            }
            try writer.writeAll(")");
        }
    };
}

fn isFloat(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .float => true,
        else => false,
    };
}

// ---------- 常用别名 ----------
pub const Vec2f = Vector(f32, 2);
pub const Vec3f = Vector(f32, 3);
pub const Vec4f = Vector(f32, 4);
pub const Vec2d = Vector(f64, 2);
pub const Vec3d = Vector(f64, 3);
pub const Vec4d = Vector(f64, 4);
pub const Vec2i = Vector(i32, 2);
pub const Vec3i = Vector(i32, 3);
pub const Vec4i = Vector(i32, 4);

// ---------- 顶层便捷函数 ----------
pub fn vec2(x: f32, y: f32) Vec2f {
    return Vec2f.init(.{ x, y });
}
pub fn vec3(x: f32, y: f32, z: f32) Vec3f {
    return Vec3f.init(.{ x, y, z });
}
pub fn vec4(x: f32, y: f32, z: f32, w: f32) Vec4f {
    return Vec4f.init(.{ x, y, z, w });
}
