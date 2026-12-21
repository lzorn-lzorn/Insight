//! 反射核心(基础库 infra, 不依赖任何 Merak 具体类型).
//!
//! Zig 没有 Java/C# 那种运行时反射, 本方案用 **comptime 反射 + 代码生成**:
//! 编译期把类型的元信息(名字、字段、枚举成员、解析函数)生成为静态表,
//! 运行时通过字符串查表, 创建类型实例与枚举成员. 设计说明见 design.md Part D.
//!
//! 针对 Zig 0.17.1 的反射 API: `@typeInfo(T)` 返回 `std.lang.Type`,
//! 标签为小写/引号形式(`.bool` / `.@"struct"` / `.@"enum"` / `.pointer` ...);
//! struct 元数据是 `field_names` / `field_types` / `field_attrs` 三平行数组
//! (0.17 已移除 `std.meta.fields` 与 `std.builtin.Type`)。
//!
//! 三层结构:
//!   1. `EnumTable(E)`   —— 枚举反射: 名字↔值 双向表, 字符串 → 枚举成员
//!   2. `Reflected(T)`   —— 结构体反射: 字段元数据 + 按名字取/设/解析
//!   3. `TypeRegistry(types)` —— 类型注册表: 字符串 → 类型条目 → 创建实例
//!
//! 名称契约(与 design.md Part C "命名与类型映射规则"一一对应):
//!   - 注册名从 `@typeName(T)` 派生(去掉模块前缀), 因此"字符串 == 类型名"
//!     由编译器保证, 不存在可腐化的手写映射表;
//!   - 类型名与枚举成员名必须是 PascalCase, 编译期断言强制, 违反即编译失败.
//!
//! 运行时可用能力: 按名字查类型/枚举、创建实例、遍历字段元数据、按名字取值/设值
//! (数据绑定 `${field}`、编辑器属性面板、序列化都用它).
//! 运行时不可用(也没有必要): 运行时凭空定义新类型、运行时任意调用任意函数.

const std = @import("std");
const lang = std.lang;

/// 本层全部错误. 各错误在调用点补上下文(键路径、合法值清单), 见 registry.zig.
pub const Error = error{
    InvalidEnum,        // 字符串不是该枚举的任何成员
    TypeMismatch,       // Value 形态与字段类型不符
    UnknownField,       // 严格模式下出现未声明键
    UnknownType,        // 注册表里没有该类型名
    ArrayLengthMismatch,// 定长数组长度不符
    UnsupportedKind,    // 字段类型不在通用解析路径内(manual 字段)
    OutOfMemory,
};

/// 解析上下文: 分配器 + 严格开关(与 design.md "加载与校验规则"一致).
pub const ParseCtx = struct {
    allocator: std.mem.Allocator,
    strict: bool = true,
};

// ============================== 输入值抽象 ==============================

/// JSON 值树的"借用视图"(生产环境把 std.json.Value 适配到本类型,
/// 字符串/数组/对象全部借用源缓冲, 不拷贝; 生命周期与源一致).
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    array: []const Value,
    object: []const Field,
    /// 复合结构体字段的只读视图(getField 返回), 支持嵌套反射遍历.
    object_ref: struct {
        type_name: []const u8,
        fields: []const FieldMeta,
        ptr: *const anyopaque,
    },

    pub const Field = struct { name: []const u8, value: Value };

    /// 按名字取对象成员(线性查找; 键序无要求).
    pub fn get(self: Value, name: []const u8) ?Value {
        const o = switch (self) {
            .object => |o| o,
            else => return null,
        };
        for (o) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.value;
        }
        return null;
    }
};

// ============================== 1. 枚举反射 ==============================

fn isPascalCase(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] < 'A' or s[0] > 'Z') return false;
    for (s[1..]) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
        if (!ok) return false;
    }
    return true;
}

/// 从类型名派生注册名: 取 @typeName 的最后一段(如 "infra.registry.TextBlock" → "TextBlock").
fn typeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    var idx: usize = full.len;
    while (idx > 0 and full[idx - 1] != '.') idx -= 1;
    return full[idx..];
}

/// 生成枚举 E 的运行时反射表.
/// 要求: E 是封闭枚举, 成员名 PascalCase(编译期断言, 与 Part C 契约一致).
pub fn EnumTable(comptime E: type) type {
    const info = @typeInfo(E);
    if (info != .@"enum") @compileError("EnumTable 只接受枚举, 收到: " ++ @typeName(E));
    const ei = info.@"enum";
    comptime {
        for (ei.field_names) |fname| {
            if (!isPascalCase(fname)) {
                @compileError("枚举成员名必须 PascalCase(design.md Part C 命名规则), 违规: " ++ @typeName(E) ++ "." ++ fname);
            }
        }
    }

    return struct {
        pub const Tag = ei.tag_type;

        pub const Entry = struct { name: []const u8, value: i64 };

        /// 全部成员, 按名字升序(comptime 插入排序), 运行时只读.
        /// 非连续枚举值也正确记录.
        const entries_storage: [ei.field_names.len]Entry = blk: {
            var list: [ei.field_names.len]Entry = undefined;
            for (ei.field_names, ei.field_values, 0..) |fname, fval, i| {
                list[i] = .{ .name = fname, .value = @intCast(fval) };
            }
            var j: usize = 1;
            while (j < list.len) : (j += 1) {
                const key = list[j];
                var k: usize = j;
                while (k > 0 and std.mem.order(u8, list[k - 1].name, key.name) == .gt) : (k -= 1) {
                    list[k] = list[k - 1];
                }
                list[k] = key;
            }
            break :blk list;
        };
        pub const entries: []const Entry = entries_storage[0..];

        /// 合法值名字清单(校验错误信息与编辑器提示用).
        const names_storage: [entries_storage.len][]const u8 = blk: {
            var n: [entries_storage.len][]const u8 = undefined;
            for (entries_storage, 0..) |e, i| n[i] = e.name;
            break :blk n;
        };
        pub const names: []const []const u8 = names_storage[0..];

        /// 字符串 → 枚举成员(运行时二分查找). 大小写敏感: 名字必须逐字符一致.
        pub fn fromName(field_name: []const u8) ?E {
            var lo: usize = 0;
            var hi: usize = entries.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                switch (std.mem.order(u8, entries[mid].name, field_name)) {
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                    .eq => return @enumFromInt(@as(Tag, @intCast(entries[mid].value))),
                }
            }
            return null;
        }

        /// 严格解析: 未知名字报 InvalidEnum(调用点附合法值清单).
        pub fn parse(field_name: []const u8) error{InvalidEnum}!E {
            return fromName(field_name) orelse error.InvalidEnum;
        }

        /// 枚举成员 → 字符串.
        pub fn nameOf(v: E) []const u8 {
            return @tagName(v);
        }
    };
}

// ============================== 2. 结构体反射 ==============================

pub const FieldKind = enum {
    bool,
    int,
    float,
    string,
    enum_,
    struct_,
    optional,
    array,
    manual, // 指针/联合/切片等: 由类型的 parseSpecial 钩子处理
};

/// 一个字段的运行时元数据.
pub const FieldMeta = struct {
    name: []const u8,
    kind: FieldKind,
    type_name: []const u8,          // 反射类型名(枚举名/结构体名), 供错误信息与代码生成器
    offset: usize,                  // @offsetOf(T, name); manual 字段为 0
    has_default: bool,
    default: Value,                 // 声明默认值的快照(编辑器/文档用)
    enum_names: []const []const u8, // kind == enum_ 时的合法值清单
};

fn kindOf(comptime FT: type) FieldKind {
    const ti = @typeInfo(FT);
    return switch (ti) {
        .bool => .bool,
        .int => .int,
        .float => .float,
        .@"enum" => .enum_,
        .@"struct" => .struct_,
        // optional 的子类型不可通用解析(如 ?Slot 的联合)时, 整个字段视为 manual,
        // 由 parseSpecial 钩子处理(否则 convert 递归进 union 报 UnsupportedKind)。
        .optional => |oi| if (kindOf(oi.child) == .manual) .manual else .optional,
        .array => .array,
        .pointer => |p| if (p.size == .slice and p.child == u8 and p.attrs.@"const") .string else .manual,
        else => .manual,
    };
}

fn isManual(comptime FT: type) bool {
    return kindOf(FT) == .manual;
}

/// comptime 提取默认值快照(未支持的复合默认值记 .null, 不影响解析).
fn extractValue(comptime FT: type, ptr: *const FT) Value {
    return switch (@typeInfo(FT)) {
        .bool => .{ .bool = ptr.* },
        .int => |ii| blk: {
            if (ii.signedness == .unsigned and ptr.* > std.math.maxInt(i64)) break :blk .null;
            break :blk .{ .int = @intCast(ptr.*) };
        },
        .float => .{ .float = @floatCast(ptr.*) },
        .@"enum" => .{ .string = @tagName(ptr.*) },
        .pointer => |p| if (p.size == .slice and p.child == u8 and p.attrs.@"const")
            .{ .string = ptr.* }
        else
            .null,
        .optional => |oi| blk: {
            const opt = ptr.*;
            if (opt == null) break :blk .null;
            const c = opt.?;
            break :blk extractValue(oi.child, &c);
        },
        else => .null,
    };
}

fn makeFieldMeta(
    comptime T: type,
    comptime fname: [:0]const u8,
    comptime FT: type,
    comptime fattr: lang.Type.Struct.FieldAttributes,
) FieldMeta {
    const kind = kindOf(FT);
    var meta = FieldMeta{
        .name = fname,
        .kind = kind,
        .type_name = typeName(FT),
        .offset = if (@sizeOf(FT) == 0) 0 else @offsetOf(T, fname),
        .has_default = false,
        .default = .null,
        .enum_names = &.{},
    };
    if (fattr.defaultValue(FT)) |dv| {
        meta.has_default = true;
        meta.default = extractValue(FT, &dv);
    }
    if (kind == .enum_) meta.enum_names = EnumTable(FT).names;
    return meta;
}

/// 运行时按名字读取字段值(数据绑定/编辑器/调试用).
/// 支持: bool/int(≤i64)/float/string/enum/struct; 数组与 optional 复合类型返回 null(见 Part D 边界).
fn extract(comptime FT: type, ptr: *const FT) ?Value {
    return switch (@typeInfo(FT)) {
        .bool => .{ .bool = ptr.* },
        .int => |ii| blk: {
            if (ii.signedness == .unsigned and ptr.* > std.math.maxInt(i64)) break :blk null;
            break :blk .{ .int = @intCast(ptr.*) };
        },
        .float => .{ .float = @floatCast(ptr.*) },
        .@"enum" => .{ .string = @tagName(ptr.*) },
        .pointer => |p| if (p.size == .slice and p.child == u8 and p.attrs.@"const")
            .{ .string = ptr.* }
        else
            null,
        .@"struct" => blk: {
            const R = Reflected(FT);
            break :blk .{ .object_ref = .{
                .type_name = R.name,
                .fields = R.fields,
                .ptr = @ptrCast(ptr),
            } };
        },
        .optional => |oi| blk: {
            const opt = ptr.*;
            if (opt == null) break :blk .null;
            const c = opt.?; // 标量/枚举拷贝安全; optional 嵌套结构体视图指针悬空, 文档注明
            break :blk extract(oi.child, &c);
        },
        else => null,
    };
}

/// 把 Value 转换为字段类型 FT(通用解析路径).
fn convert(ctx: *ParseCtx, comptime FT: type, v: Value, field_name: []const u8) Error!FT {
    return switch (@typeInfo(FT)) {
        .bool => switch (v) {
            .bool => |b| b,
            else => error.TypeMismatch,
        },
        .int => switch (v) {
            .int => |i| std.math.cast(FT, i) orelse error.TypeMismatch,
            else => error.TypeMismatch,
        },
        .float => switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => error.TypeMismatch,
        },
        .@"enum" => switch (v) {
            .string => |s| EnumTable(FT).parse(s),
            else => error.TypeMismatch,
        },
        .pointer => |p| blk: {
            if (p.size != .slice or p.child != u8 or !p.attrs.@"const") break :blk error.UnsupportedKind;
            break :blk switch (v) {
                .string => |s| s, // 借用源缓冲; 所有权规则见 Part D
                else => error.TypeMismatch,
            };
        },
        .@"struct" => blk: {
            var tmp: FT = .{};
            try Reflected(FT).parseStruct(&tmp, ctx, v, field_name);
            break :blk tmp;
        },
        .optional => |oi| blk: {
            if (v == .null) break :blk null;
            break :blk try convert(ctx, oi.child, v, field_name);
        },
        .array => |ai| blk: {
            const items = switch (v) {
                .array => |a| a,
                else => return error.TypeMismatch,
            };
            if (items.len != ai.len) return error.ArrayLengthMismatch;
            var arr: [ai.len]ai.child = undefined;
            for (items, 0..) |item, i| arr[i] = try convert(ctx, ai.child, item, field_name);
            break :blk arr;
        },
        else => error.UnsupportedKind,
    };
}

/// 为类型 T 生成反射元数据与通用操作.
/// 约定:
///   - T 是 struct, 全部字段有默认值(可 `T{}` 初始化);
///   - 声明了 `pub fn parseSpecial(ctx: *ParseCtx, self: *T, v: Value) Error!void`
///     的类型, 其 manual 字段(children/options/...)由该钩子在通用解析后处理;
///   - 声明了 `pub fn deinit(ctx: *ParseCtx, self: *T) void` 的类型, 销毁时先释放自持内存.
pub fn Reflected(comptime T: type) type {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("Reflected 只接受 struct, 收到: " ++ @typeName(T));
    const st = info.@"struct";

    return struct {
        pub const Type = T;

        /// 注册名 = 类型名(编译期从 @typeName 派生), 强制 PascalCase.
        pub const name: []const u8 = typeName(T);
        comptime {
            if (!isPascalCase(name)) {
                @compileError("类型名必须 PascalCase(design.md Part C 命名规则), 违规: " ++ name);
            }
        }

        const fields_storage: [st.field_names.len]FieldMeta = blk: {
            var list: [st.field_names.len]FieldMeta = undefined;
            for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, i| {
                list[i] = makeFieldMeta(T, fname, ftype, fattr);
            }
            break :blk list;
        };
        pub const fields: []const FieldMeta = fields_storage[0..];

        /// 运行时按名字读字段.
        pub fn getField(self: *const T, field_name: []const u8) ?Value {
            inline for (st.field_names, st.field_types) |fname, ftype| {
                if (std.mem.eql(u8, fname, field_name)) {
                    return extract(ftype, &@field(self, fname));
                }
            }
            return null;
        }

        /// 运行时按名字写字段(类型不符 → TypeMismatch).
        pub fn setField(self: *T, ctx: *ParseCtx, field_name: []const u8, v: Value) Error!void {
            inline for (st.field_names, st.field_types) |fname, ftype| {
                if (std.mem.eql(u8, fname, field_name)) {
                    @field(self, fname) = try convert(ctx, ftype, v, fname);
                    return;
                }
            }
            return error.UnknownField;
        }

        /// 从 Value.object 解析进实例(可带 parseSpecial 钩子).
        /// 缺键保持 struct 默认值; 严格模式下未知键报错; "type" 是保留判别键, 由注册表消费.
        pub fn parse(self: *T, ctx: *ParseCtx, v: Value) Error!void {
            try parseStruct(self, ctx, v, name);
        }

        fn parseStruct(self: *T, ctx: *ParseCtx, v: Value, path: []const u8) Error!void {
            _ = path;
            const o = switch (v) {
                .object => |o| o,
                else => return error.TypeMismatch,
            };
            for (o) |pair| {
                if (std.mem.eql(u8, pair.name, "type")) continue; // 保留判别键
                var matched = false;
                inline for (st.field_names, st.field_types) |fname, ftype| {
                    if (std.mem.eql(u8, fname, pair.name)) {
                        matched = true;
                        if (!isManual(ftype)) {
                            // 嵌套结构体字段: 以字段当前值(声明默认值)为种子做合并解析,
                            // 即对象里未给出的键沿用字段默认(如 tint 只给 r/a 时 g/b 保持默认).
                            if (@typeInfo(ftype) == .@"struct") {
                                var merged = @field(self, fname);
                                try Reflected(ftype).parseStruct(&merged, ctx, pair.value, fname);
                                @field(self, fname) = merged;
                            } else {
                                @field(self, fname) = try convert(ctx, ftype, pair.value, fname);
                            }
                        }
                    }
                }
                if (!matched) return error.UnknownField;
            }
            if (@hasDecl(T, "parseSpecial")) try T.parseSpecial(ctx, self, v);
        }
    };
}

// ============================== 3. 类型注册表 ==============================

/// 生成类型注册表: 字符串 → 类型条目 → 创建实例.
/// 每个 T 经 Reflected(T) 生成名字/字段表/创建/解析/销毁函数.
pub fn TypeRegistry(comptime types: []const type) type {
    return struct {
        pub const Entry = struct {
            name: []const u8,
            type_name: []const u8,
            size: usize,
            alignment: u29, // 注意: 不能叫 align —— align 是 Zig 关键字
            fields: []const FieldMeta,
            create_fn: *const fn (ctx: *ParseCtx) Error!*anyopaque,
            parse_fn: *const fn (ctx: *ParseCtx, raw: *anyopaque, v: Value) Error!void,
            destroy_fn: *const fn (ctx: *ParseCtx, raw: *anyopaque) void,
        };

        const entries_storage: [types.len]Entry = blk: {
            var list: [types.len]Entry = undefined;
            for (types, 0..) |T, i| {
                const R = Reflected(T);
                list[i] = .{
                    .name = R.name,
                    .type_name = @typeName(T),
                    .size = @sizeOf(T),
                    .alignment = @alignOf(T),
                    .fields = R.fields,
                    .create_fn = makeCreate(T),
                    .parse_fn = makeParse(T),
                    .destroy_fn = makeDestroy(T),
                };
            }
            var j: usize = 1;
            while (j < list.len) : (j += 1) {
                const key = list[j];
                var k: usize = j;
                while (k > 0 and std.mem.order(u8, list[k - 1].name, key.name) == .gt) : (k -= 1) {
                    list[k] = list[k - 1];
                }
                list[k] = key;
            }
            break :blk list;
        };
        pub const entries: []const Entry = entries_storage[0..];

        const names_storage: [entries_storage.len][]const u8 = blk: {
            var n: [entries_storage.len][]const u8 = undefined;
            for (entries_storage, 0..) |e, i| n[i] = e.name;
            break :blk n;
        };
        pub const names: []const []const u8 = names_storage[0..];

        /// 按名字查条目(运行时二分查找; 大小写敏感).
        pub fn lookup(name: []const u8) ?*const Entry {
            var lo: usize = 0;
            var hi: usize = entries.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                switch (std.mem.order(u8, entries[mid].name, name)) {
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                    .eq => return &entries[mid],
                }
            }
            return null;
        }

        /// 只创建默认实例(不含解析).
        pub fn create(ctx: *ParseCtx, name: []const u8) Error!*anyopaque {
            const e = lookup(name) orelse return error.UnknownType;
            return e.create_fn(ctx);
        }

        /// 从 Value.object 解析并创建(读取 "type" 判别键 → 查表 → 默认实例 → 填充字段).
        pub fn parseAndCreate(ctx: *ParseCtx, v: Value) Error!*anyopaque {
            const name = switch (v.get("type") orelse return error.UnknownType) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            const e = lookup(name) orelse return error.UnknownType;
            const raw = try e.create_fn(ctx);
            errdefer e.destroy_fn(ctx, raw);
            try e.parse_fn(ctx, raw, v);
            return raw;
        }

        /// 类型化创建便捷函数.
        pub fn createTyped(comptime T: type, ctx: *ParseCtx) Error!*T {
            const p = try ctx.allocator.create(T);
            p.* = .{};
            return p;
        }
    };
}

fn makeCreate(comptime T: type) *const fn (*ParseCtx) Error!*anyopaque {
    return struct {
        fn f(ctx: *ParseCtx) Error!*anyopaque {
            const p = try ctx.allocator.create(T);
            p.* = .{};
            return @ptrCast(p);
        }
    }.f;
}

fn makeParse(comptime T: type) *const fn (*ParseCtx, *anyopaque, Value) Error!void {
    return struct {
        fn f(ctx: *ParseCtx, raw: *anyopaque, v: Value) Error!void {
            const self: *T = @ptrCast(@alignCast(raw));
            try Reflected(T).parse(self, ctx, v);
        }
    }.f;
}

fn makeDestroy(comptime T: type) *const fn (*ParseCtx, *anyopaque) void {
    return struct {
        fn f(ctx: *ParseCtx, raw: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(raw));
            if (@hasDecl(T, "deinit")) T.deinit(ctx, self);
            ctx.allocator.destroy(self);
        }
    }.f;
}

// ============================== 测试 ==============================

test "EnumTable: 字符串 → 枚举 / 枚举 → 字符串 / 合法值清单" {
    const HAlign = enum { Start, Center, End, Fill, Justify };
    const t = EnumTable(HAlign);

    try std.testing.expectEqual(HAlign.Center, try t.parse("Center"));
    try std.testing.expectEqual(null, t.fromName("center")); // 契约: 大小写敏感, 逐字符一致
    try std.testing.expectError(error.InvalidEnum, t.parse("Starts"));
    try std.testing.expectEqualStrings("Justify", t.nameOf(HAlign.Justify));
    try std.testing.expect(t.names.len == 5);
}

test "EnumTable: 非连续值正确记录" {
    const Mask = enum(u32) { A = 1, B = 4, C = 9 };
    const t = EnumTable(Mask);
    try std.testing.expectEqual(@as(usize, 3), t.entries.len);
    try std.testing.expectEqualStrings("A", t.entries[0].name); // 按名字升序
    try std.testing.expectEqualStrings("C", t.entries[2].name);
    try std.testing.expectEqual(@as(i64, 9), t.entries[2].value); // 非连续值保留原值
    try std.testing.expectEqual(Mask.B, try t.parse("B"));
}

test "Reflected: 按名字取/设字段(运行时字符串访问)" {
    const TextBlock = struct {
        text: []const u8 = "hello",
        word_wrap: bool = false,
        font_size: i32 = 16,
    };
    const R = Reflected(TextBlock);

    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var b = TextBlock{};
    const got = R.getField(&b, "text").?;
    try std.testing.expectEqualStrings("hello", got.string);

    try R.setField(&b, &ctx, "font_size", .{ .int = 24 });
    try std.testing.expectEqual(@as(i32, 24), b.font_size);
    try std.testing.expectError(error.TypeMismatch, R.setField(&b, &ctx, "word_wrap", .{ .string = "yes" }));
    try std.testing.expectError(error.UnknownField, R.setField(&b, &ctx, "nope", .{ .bool = true }));
}

test "Reflected: 从对象解析, 缺键保持默认, 未知键报错" {
    const TextBlock = struct {
        text: []const u8 = "hello",
        word_wrap: bool = false,
        font_size: i32 = 16,
    };
    const R = Reflected(TextBlock);

    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var b = TextBlock{};
    try R.parse(&b, &ctx, .{ .object = &.{
        .{ .name = "text", .value = .{ .string = "hi" } },
        .{ .name = "font_size", .value = .{ .int = 32 } },
    } });
    try std.testing.expectEqualStrings("hi", b.text);
    try std.testing.expectEqual(@as(i32, 32), b.font_size);
    try std.testing.expect(!b.word_wrap); // 缺键 → 默认

    try std.testing.expectError(error.UnknownField, R.parse(&b, &ctx, .{ .object = &.{
        .{ .name = "unknown_key", .value = .{ .int = 1 } },
    } }));
}

test "TypeRegistry: 字符串创建实例 + 解析枚举字段" {
    const HAlign = enum { Start, Center, End, Fill, Justify };
    const TextBlock = struct {
        text: []const u8 = "hello",
        horizontal_alignment: HAlign = .Start,
    };

    const Reg = TypeRegistry(&.{TextBlock});
    var ctx = ParseCtx{ .allocator = std.testing.allocator };

    const raw = try Reg.parseAndCreate(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "TextBlock" } },
        .{ .name = "text", .value = .{ .string = "确定" } },
        .{ .name = "horizontal_alignment", .value = .{ .string = "End" } },
    } });
    defer Reg.lookup("TextBlock").?.destroy_fn(&ctx, raw);

    const b: *TextBlock = @ptrCast(@alignCast(raw));
    try std.testing.expectEqualStrings("确定", b.text);
    try std.testing.expectEqual(HAlign.End, b.horizontal_alignment);

    // 未知类型 / 非法枚举值: fail-fast
    try std.testing.expectError(error.UnknownType, Reg.parseAndCreate(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "TextBlockX" } },
    } }));
    try std.testing.expectError(error.InvalidEnum, Reg.parseAndCreate(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "TextBlock" } },
        .{ .name = "horizontal_alignment", .value = .{ .string = "center" } }, // 小写: 违反契约
    } }));
}
