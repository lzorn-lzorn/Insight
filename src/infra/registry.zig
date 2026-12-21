//! Merak 注册表层: 用 reflect.zig 的机制注册 Merak 的具体类型,
//! 演示 design.md Part C 的 JSON 格式 → 运行时类型的完整管线:
//!
//!   Value.object("type": "Button", ...)
//!     → WidgetRegistry.parseAndCreate()     (字符串 → 类型条目 → 创建实例)
//!     → Reflected(Button).parse()           (通用字段解析: 标量/枚举/定长数组/嵌套结构体)
//!     → Button.parseSpecial()               (manual 字段: children 等)
//!     → 校验失败 → UnknownType / InvalidEnum / UnknownField (fail-fast)
//!
//! 运行(需要 zig 0.17.x):
//!   zig run src/infra/registry.zig          # 演示: 解析示例窗口并打印
//!   zig test src/infra/registry.zig         # 单元测试
//!
//! 注: 演示不含 std.json 适配(0.17 的 std.json API 以当时标准库为准);
//! 生产解析器把 std.json.Value 借用转换为 refl.Value 后即可复用本层全部逻辑.

const std = @import("std");
pub const refl = @import("reflect.zig");

/// registry 层错误: 反射层错误 + 本层的槽兼容错误.
pub const Error = refl.Error || error{SlotMismatch};
pub const Value = refl.Value;
pub const ParseCtx = refl.ParseCtx;

// ============================== 共享枚举(Part C 集中枚举表) ==============================
// 成员名 PascalCase, 与 JSON 字符串逐字符一致(EnumTable 编译期强制).

pub const HAlign = enum { Start, Center, End, Fill, Justify };
pub const VAlign = enum { Top, Center, Bottom, Fill };
/// FlexibleSlot.align_self 的交叉轴对齐(含 Auto: 继承父容器 align).
pub const AlignSelf = enum { Auto, Start, Center, End, Stretch };
pub const CanvasPreset = enum {
    TopLeft,
    TopCenter,
    TopRight,
    CenterLeft,
    Center,
    CenterRight,
    BottomLeft,
    BottomCenter,
    BottomRight,
    StretchTop,
    StretchCenter,
    StretchBottom,
    StretchLeft,
    StretchMiddle,
    StretchRight,
    StretchAll,
};
pub const ImageFit = enum { Contain, Cover, Stretch, None };
pub const ImageLoading = enum { Eager, Lazy };
pub const IconPosition = enum { Left, Right, Top, Bottom };
pub const ButtonType = enum { Normal, Primary, Danger };
pub const ChildrenLayout = enum { None, DontCare, FlexHorizontalLeft, FlexHorizontalRight, FlexVerticalTop, FlexVerticalBottom };

// ============================== 共享数据结构体(嵌套字段走 struct_ 反射) ==============================

pub const Rgba = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,
};

pub const Insets = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
};

// ============================== Slot 域(判别键同为 "type", 在 slot 域内解析) ==============================

/// 归一化锚点(Part C CanvasSlot: 相对父容器内容矩形, 允许 <0 或 >1)。
pub const Anchors = struct {
    min: [2]f32 = .{ 0, 0 },
    max: [2]f32 = .{ 0, 0 },
};

/// 拉伸方向边距(Part C CanvasSlot.offsets)。
pub const Offsets = struct {
    start: [2]f32 = .{ 0, 0 },
    end: [2]f32 = .{ 0, 0 },
};

pub const CanvasSlot = struct {
    anchors: Anchors = .{},
    position: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 0, 0 },
    pivot: [2]f32 = .{ 0, 0 },
    rotation: f32 = 0,
    zorder: i32 = 0,
    offsets: Offsets = .{},
    layout: CanvasPreset = .TopLeft,
    /// 解析期标记: JSON 显式给出的 anchors/pivot 优先于 layout 预设(默认字段值无法区分"未写")。
    anchors_explicit: bool = false,
    pivot_explicit: bool = false,
};

pub const FlexibleSlot = struct {
    flex_grow: f32 = 0,
    flex_basis: f32 = 0,
    flex_shrink: f32 = 1,
    align_self: AlignSelf = .Stretch,
    margin: Insets = .{},
};

pub const LeafSlot = struct {
    padding: Insets = .{},
    horizontal_alignment: HAlign = .Fill,
    vertical_alignment: VAlign = .Center,
    enable_layout: bool = true,
};

pub const GridSlot = struct {
    row: i32 = 0,
    column: i32 = 0,
    row_span: i32 = 1,
    column_span: i32 = 1,
};

pub const StackSlot = struct {
    offset: [2]f32 = .{ 0, 0 },
    pivot: [2]f32 = .{ 0.5, 0.5 },
    zorder: i32 = 0,
};

pub const SlotTag = enum { CanvasSlot, FlexibleSlot, LeafSlot, GridSlot, StackSlot };
pub const Slot = union(SlotTag) {
    CanvasSlot: CanvasSlot,
    FlexibleSlot: FlexibleSlot,
    LeafSlot: LeafSlot,
    GridSlot: GridSlot,
    StackSlot: StackSlot,

    /// 从 JSON 解析任意 slot(不校验父容器; 父容器兼容校验用 parseSlotFor)。
    /// 控件公共属性 "slot" 由各控件的 parseSpecial 经本方法装配。
    pub fn parseFromJson(ctx: *refl.ParseCtx, v: refl.Value) refl.Error!Slot {
        const tname = switch (v.get("type") orelse return error.UnknownType) {
            .string => |s| s,
            else => return error.TypeMismatch,
        };
        const tag = refl.EnumTable(SlotTag).parse(tname) catch return error.UnknownType;
        const raw = try SlotRegistry.parseAndCreate(ctx, v);
        defer {
            const e = SlotRegistry.lookup(tname).?;
            e.destroy_fn(ctx, raw);
        }
        return switch (tag) {
            .CanvasSlot => blk: {
                var cs = @as(*CanvasSlot, @ptrCast(@alignCast(raw))).*;
                cs.anchors_explicit = v.get("anchors") != null;
                cs.pivot_explicit = v.get("pivot") != null;
                break :blk .{ .CanvasSlot = cs };
            },
            .FlexibleSlot => .{ .FlexibleSlot = @as(*FlexibleSlot, @ptrCast(@alignCast(raw))).* },
            .LeafSlot => .{ .LeafSlot = @as(*LeafSlot, @ptrCast(@alignCast(raw))).* },
            .GridSlot => .{ .GridSlot = @as(*GridSlot, @ptrCast(@alignCast(raw))).* },
            .StackSlot => .{ .StackSlot = @as(*StackSlot, @ptrCast(@alignCast(raw))).* },
        };
    }
};

/// slot 域注册表: {"type": "CanvasSlot", ...} → 对应 slot 结构体.
/// 与 Part C "Slot 布局"的父容器兼容表对应, 兼容性校验见 parseSlotFor.
pub const SlotRegistry = refl.TypeRegistry(&.{ CanvasSlot, FlexibleSlot, LeafSlot, GridSlot, StackSlot });

/// 父容器(Part C 兼容表左列).
pub const SlotParent = enum { CanvasPanel, HorizontalBox, VerticalBox, LinearPanel, Grid, StackPanel, LeafHost };

fn slotParentAllows(parent: SlotParent, tag: SlotTag) bool {
    return switch (parent) {
        .CanvasPanel => tag == .CanvasSlot,
        .HorizontalBox, .VerticalBox, .LinearPanel => tag == .FlexibleSlot,
        .Grid => tag == .GridSlot,
        .StackPanel => tag == .StackSlot,
        .LeafHost => tag == .LeafSlot,
    };
}

/// 按父容器解析并校验 slot(不匹配 → SlotMismatch, fail-fast).
/// 实现要点: "type" 字符串先经 EnumTable(SlotTag) 得判别 tag
/// (槽类型成员名 == 类型名 == JSON 字符串, 契约的又一体现),
/// 再经 SlotRegistry 创建对应结构体实例, 包装进 Slot 联合.
pub fn parseSlotFor(ctx: *ParseCtx, parent: SlotParent, v: Value) Error!Slot {
    const tname = switch (v.get("type") orelse return error.UnknownType) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };
    const tag = refl.EnumTable(SlotTag).parse(tname) catch return error.UnknownType;
    if (!slotParentAllows(parent, tag)) return error.SlotMismatch;

    const raw = try SlotRegistry.parseAndCreate(ctx, v);
    defer {
        const e = SlotRegistry.lookup(tname).?;
        e.destroy_fn(ctx, raw);
    }
    return switch (tag) {
        .CanvasSlot => .{ .CanvasSlot = @as(*CanvasSlot, @ptrCast(@alignCast(raw))).* },
        .FlexibleSlot => .{ .FlexibleSlot = @as(*FlexibleSlot, @ptrCast(@alignCast(raw))).* },
        .LeafSlot => .{ .LeafSlot = @as(*LeafSlot, @ptrCast(@alignCast(raw))).* },
        .GridSlot => .{ .GridSlot = @as(*GridSlot, @ptrCast(@alignCast(raw))).* },
        .StackSlot => .{ .StackSlot = @as(*StackSlot, @ptrCast(@alignCast(raw))).* },
    };
}

// ============================== Widget 域 ==============================

pub const TextBlock = struct {
    text: []const u8 = "hello world",
    word_wrap: bool = false,
    font_size: i32 = 16,
    font_color: Rgba = .{ .a = 255 },
    horizontal_alignment: HAlign = .Start,
    vertical_alignment: VAlign = .Center,
    // 演示 optional 字段: null 表示未设置
    overflow: ?Overflow = null,
    /// 背景色(a=0 表示透明); divider/占位条用空文本 + 背景色实现。
    background_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    /// 字重(>=600 用粗体字面; 渲染层映射字体 face)。
    font_weight: i32 = 400,
    /// 行距(额外像素; 0 = 默认行高)。
    line_spacing: i32 = 0,
    /// 最大行数(0 = 不限; 超出按 overflow 处理)。
    max_lines: i32 = 0,
    /// 整体不透明度(0..1; 叶节点直接乘进顶点 alpha, 容器见 CanvasPanel.opacity)。
    opacity: f32 = 1.0,
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *TextBlock, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
    }
};

pub const Overflow = enum { Clip, Ellipsis, Scroll };

pub const Image = struct {
    source: []const u8 = "",
    fit: ImageFit = .Contain,
    /// 白底镂空: 近白像素(>=250)转透明, 让父容器背景(渐变天空)透出来。
    white_transparent: bool = false,
    /// fit 溢出对齐(0,0=左上, 0.5,0.5=居中); Cover/Contain 的偏移按此锚定。
    fit_anchor: [2]f32 = .{ 0.5, 0.5 },
    tint: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    preserve_aspect: bool = true,
    loading: ImageLoading = .Eager,
    /// 九宫格切分(四边 inset; 全 0 = 直接拉伸)。
    nine_patch: Insets = .{},
    opacity: f32 = 1.0,
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *Image, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
    }
};

pub const Button = struct {
    text: []const u8 = "确定",
    icon: []const u8 = "",
    icon_position: IconPosition = .Left,
    button_type: ButtonType = .Normal,
    repeat: bool = false,
    on_click: []const u8 = "",
    // 样式(渲染层消费; 缺省为普通按钮外观)
    background_color: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    text_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    font_size: i32 = 24,
    font_weight: i32 = 400,
    corner_radius: i32 = 0,
    padding: Insets = .{ .left = 24, .top = 12, .right = 24, .bottom = 12 },
    min_width: i32 = 0,
    min_height: i32 = 0,
    icon_size: i32 = 0, // 0 = 由 font_size 推导
    /// 阴影: shadow_radius>0 时在按钮后画模糊圆角阴影。
    shadow_radius: i32 = 0,
    shadow_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 90 },
    shadow_offset: [2]f32 = .{ 0, 0 },
    /// 交互态样式(a=0 表示未设置 → 用自动态: hover 提亮 / pressed 压暗)。
    hover_background_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    pressed_background_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    opacity: f32 = 1.0,
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *Button, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
    }
};

/// 容器示例: children 是 manual 字段, 由 parseSpecial 解析(经 WidgetRegistry 递归),
/// deinit 释放自持内存 —— 展示通用路径之外的钩子约定.
pub const CanvasPanel = struct {
    clip_children: bool = true,
    /// 背景垂直渐变(上→下); background_top.a=0 表示不画背景。
    background_top: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    background_bottom: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    /// 子树整体不透明度(<1 时整棵子树离屏合成后再贴回, 保证正确混合)。
    opacity: f32 = 1.0,
    children: []Widget = &.{},
    slot: ?Slot = null,

    // 钩子约定(design.md Part D D5): parseSpecial 返回反射层错误集
    // (SlotMismatch 只出现在 registry 自己的解析函数里, 不经钩子路径).
    pub fn parseSpecial(ctx: *ParseCtx, self: *CanvasPanel, v: Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
        const cv = v.get("children") orelse return;
        const arr = switch (cv) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const list = try ctx.allocator.alloc(Widget, arr.len);
        errdefer ctx.allocator.free(list);
        for (arr, 0..) |item, i| {
            list[i] = try parseWidget(ctx, item);
        }
        self.children = list;
    }

    pub fn deinit(ctx: *ParseCtx, self: *CanvasPanel) void {
        ctx.allocator.free(self.children);
    }
};

pub const HorizontalBox = struct {
    spacing: i32 = 8,
    justify: Justify = .Start,
    @"align": Align = .Stretch,
    children: []Widget = &.{},
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *ParseCtx, self: *HorizontalBox, v: Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
        const cv = v.get("children") orelse return;
        const arr = switch (cv) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const list = try ctx.allocator.alloc(Widget, arr.len);
        errdefer ctx.allocator.free(list);
        for (arr, 0..) |item, i| {
            list[i] = try parseWidget(ctx, item);
        }
        self.children = list;
    }

    pub fn deinit(ctx: *ParseCtx, self: *HorizontalBox) void {
        ctx.allocator.free(self.children);
    }
};

/// 主轴上子控件的排布(Part C Justify)。
pub const Justify = enum { Start, Center, End, SpaceBetween, SpaceAround };
/// 交叉轴对齐(Part C Align)。
pub const Align = enum { Start, Center, End, Stretch };

pub const VerticalBox = struct {
    spacing: i32 = 8,
    justify: Justify = .Start,
    // align 是 Zig 关键字, 引号标识符 @"align" 保持字段名(与 JSON 键)不变
    @"align": Align = .Stretch,
    children: []Widget = &.{},
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *VerticalBox, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
        const cv = v.get("children") orelse return;
        const arr = switch (cv) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const list = try ctx.allocator.alloc(Widget, arr.len);
        errdefer ctx.allocator.free(list);
        for (arr, 0..) |item, i| {
            list[i] = try parseWidget(ctx, item);
        }
        self.children = list;
    }

    pub fn deinit(ctx: *refl.ParseCtx, self: *VerticalBox) void {
        ctx.allocator.free(self.children);
    }
};

pub const Grid = struct {
    columns: i32 = 1,
    rows: i32 = 0, // 0 = 按列数自动算
    row_gap: i32 = 0,
    column_gap: i32 = 0,
    @"align": Align = .Stretch,
    children: []Widget = &.{},
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *Grid, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
        const cv = v.get("children") orelse return;
        const arr = switch (cv) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const list = try ctx.allocator.alloc(Widget, arr.len);
        errdefer ctx.allocator.free(list);
        for (arr, 0..) |item, i| {
            list[i] = try parseWidget(ctx, item);
        }
        self.children = list;
    }

    pub fn deinit(ctx: *ParseCtx, self: *Grid) void {
        ctx.allocator.free(self.children);
    }
};

/// 重叠容器: 子控件按 StackSlot(offset/pivot/zorder) 叠放。
pub const StackPanel = struct {
    children: []Widget = &.{},
    slot: ?Slot = null,

    pub fn parseSpecial(ctx: *refl.ParseCtx, self: *StackPanel, v: refl.Value) refl.Error!void {
        if (v.get("slot")) |sv| self.slot = try Slot.parseFromJson(ctx, sv);
        const cv = v.get("children") orelse return;
        const arr = switch (cv) {
            .array => |a| a,
            else => return error.TypeMismatch,
        };
        const list = try ctx.allocator.alloc(Widget, arr.len);
        errdefer ctx.allocator.free(list);
        for (arr, 0..) |item, i| {
            list[i] = try parseWidget(ctx, item);
        }
        self.children = list;
    }

    pub fn deinit(ctx: *ParseCtx, self: *StackPanel) void {
        ctx.allocator.free(self.children);
    }
};

/// 控件判别联合: 成员名 == 类型名 == JSON 字符串(契约的又一体现).
pub const WidgetTag = enum { TextBlock, Image, Button, CanvasPanel, HorizontalBox, VerticalBox, Grid, StackPanel };
pub const Widget = union(WidgetTag) {
    TextBlock: TextBlock,
    Image: Image,
    Button: Button,
    CanvasPanel: CanvasPanel,
    HorizontalBox: HorizontalBox,
    VerticalBox: VerticalBox,
    Grid: Grid,
    StackPanel: StackPanel,
};

/// 控件域注册表: {"type": "TextBlock", ...} → *Widget.
pub const WidgetRegistry = refl.TypeRegistry(&.{ TextBlock, Image, Button, CanvasPanel, HorizontalBox, VerticalBox, Grid, StackPanel });

/// 解析一个控件对象, 包装为 Widget 联合**值**(接管所有权).
///
/// 为什么不是 *Widget 指针: 注册表分配的是具体控件结构体(Button 等),
/// 其内存布局与 tagged union 的 tag+payload 布局不同, 直接 ptrCast 成 *Widget
/// 会读错位内存(联合 tag 读到的将是结构体首字节). 正确姿势:
///   1. 按 "type" 字符串经 EnumTable(WidgetTag) 得到判别 tag(成员名 == 类型名契约);
///   2. 注册表创建并填充具体结构体;
///   3. 按值拷贝进联合(容器的 children 切片所有权随拷贝转移);
///   4. 用普通 destroy 释放结构体壳 —— 不调 deinit, 否则会释放已转移的切片.
pub fn parseWidget(ctx: *ParseCtx, v: Value) refl.Error!Widget {
    const name = switch (v.get("type") orelse return error.UnknownType) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };
    const tag = refl.EnumTable(WidgetTag).parse(name) catch return error.UnknownType;
    const raw = try WidgetRegistry.parseAndCreate(ctx, v);
    defer destroyRaw(ctx, tag, raw);
    return switch (tag) {
        .TextBlock => .{ .TextBlock = @as(*TextBlock, @ptrCast(@alignCast(raw))).* },
        .Image => .{ .Image = @as(*Image, @ptrCast(@alignCast(raw))).* },
        .Button => .{ .Button = @as(*Button, @ptrCast(@alignCast(raw))).* },
        .CanvasPanel => .{ .CanvasPanel = @as(*CanvasPanel, @ptrCast(@alignCast(raw))).* },
        .HorizontalBox => .{ .HorizontalBox = @as(*HorizontalBox, @ptrCast(@alignCast(raw))).* },
        .VerticalBox => .{ .VerticalBox = @as(*VerticalBox, @ptrCast(@alignCast(raw))).* },
        .Grid => .{ .Grid = @as(*Grid, @ptrCast(@alignCast(raw))).* },
        .StackPanel => .{ .StackPanel = @as(*StackPanel, @ptrCast(@alignCast(raw))).* },
    };
}

/// 普通释放具体控件结构体(不调 deinit; 所有权已转移给联合拷贝).
fn destroyRaw(ctx: *ParseCtx, tag: WidgetTag, raw: *anyopaque) void {
    switch (tag) {
        .TextBlock => ctx.allocator.destroy(@as(*TextBlock, @ptrCast(@alignCast(raw)))),
        .Image => ctx.allocator.destroy(@as(*Image, @ptrCast(@alignCast(raw)))),
        .Button => ctx.allocator.destroy(@as(*Button, @ptrCast(@alignCast(raw)))),
        .CanvasPanel => ctx.allocator.destroy(@as(*CanvasPanel, @ptrCast(@alignCast(raw)))),
        .HorizontalBox => ctx.allocator.destroy(@as(*HorizontalBox, @ptrCast(@alignCast(raw)))),
        .VerticalBox => ctx.allocator.destroy(@as(*VerticalBox, @ptrCast(@alignCast(raw)))),
        .Grid => ctx.allocator.destroy(@as(*Grid, @ptrCast(@alignCast(raw)))),
        .StackPanel => ctx.allocator.destroy(@as(*StackPanel, @ptrCast(@alignCast(raw)))),
    }
}

/// 销毁 Widget 值: 释放容器自持的 children 切片.
/// TODO(Part D 边界): 递归销毁嵌套容器(当前演示只到一层).
pub fn destroyWidget(ctx: *ParseCtx, w: *Widget) void {
    switch (w.*) {
        .CanvasPanel => |cp| ctx.allocator.free(cp.children),
        .HorizontalBox => |hb| ctx.allocator.free(hb.children),
        .VerticalBox => |vb| ctx.allocator.free(vb.children),
        .Grid => |g| ctx.allocator.free(g.children),
        .StackPanel => |sp| ctx.allocator.free(sp.children),
        else => {},
    }
}

// ============================== 窗口(schema)域 ==============================

pub const Schema = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    size: [2]i32 = .{ 1920, 1080 },
    zorder: i32 = 1,
    minimizable: bool = true,
    maximizable: bool = true,
    resizable: bool = true,
    moveable: bool = false,
    modal: bool = false,
    children_layout: ChildrenLayout = .DontCare,
};

pub const Window = struct {
    schema: Schema = .{},
    root: Widget = .{ .TextBlock = .{} },
};

/// 完整窗口解析: 顶层 {"version", "schema", "root"}.
/// version 校验由调用方先行(见 design.md Part C "加载与校验规则").
pub fn parseWindow(ctx: *ParseCtx, v: Value) refl.Error!Window {
    var w = Window{};
    if (v.get("schema")) |sv| {
        try refl.Reflected(Schema).parse(&w.schema, ctx, sv);
    }
    if (v.get("root")) |rv| {
        w.root = try parseWidget(ctx, rv);
    }
    return w;
}

// ============================== 演示 ==============================

fn sampleWindow() Value {
    // 模拟 JSONC 剥离注释、std.json 解析后的值树:
    // {
    //   "version": 1,
    //   "schema": { "name": "main_window", "size": [1920, 1080], "children_layout": "DontCare" },
    //   "root": {
    //     "type": "HorizontalBox",
    //     "children": [
    //       { "type": "Button", "text": "确定", "button_type": "Primary", "on_click": "OnSaveClicked" },
    //       { "type": "Image", "source": "textures/icon.png", "fit": "Contain" }
    //     ]
    //   }
    // }
    return .{ .object = &.{
        .{ .name = "version", .value = .{ .int = 1 } },
        .{ .name = "schema", .value = .{ .object = &.{
            .{ .name = "name", .value = .{ .string = "main_window" } },
            .{ .name = "size", .value = .{ .array = &.{ .{ .int = 1920 }, .{ .int = 1080 } } } },
            .{ .name = "children_layout", .value = .{ .string = "DontCare" } },
        } } },
        .{ .name = "root", .value = .{ .object = &.{
            .{ .name = "type", .value = .{ .string = "HorizontalBox" } },
            .{ .name = "children", .value = .{ .array = &.{
                .{ .object = &.{
                    .{ .name = "type", .value = .{ .string = "Button" } },
                    .{ .name = "text", .value = .{ .string = "确定" } },
                    .{ .name = "button_type", .value = .{ .string = "Primary" } },
                    .{ .name = "on_click", .value = .{ .string = "OnSaveClicked" } },
                } },
                .{ .object = &.{
                    .{ .name = "type", .value = .{ .string = "Image" } },
                    .{ .name = "source", .value = .{ .string = "textures/icon.png" } },
                    .{ .name = "fit", .value = .{ .string = "Contain" } },
                } },
            } } },
        } } },
    } };
}

pub fn main() !void {
    var ctx = ParseCtx{ .allocator = std.heap.page_allocator };

    const w = try parseWindow(&ctx, sampleWindow());
    std.debug.print("window: schema.name={s}, size=[{d},{d}], layout={s}\n", .{
        w.schema.name, w.schema.size[0], w.schema.size[1], @tagName(w.schema.children_layout),
    });
    std.debug.print("root type: {s}\n", .{@tagName(w.root)});

    // 运行时按名字检查信息: 数据绑定 ${field}、属性面板、序列化都用它
    switch (w.root) {
        .HorizontalBox => |box| {
            for (box.children) |child| {
                switch (child) {
                    .Button => |b| {
                        const text = refl.Reflected(Button).getField(&b, "text").?;
                        std.debug.print("  child {s}: text={s} (经 getField 反射读取)\n", .{ @tagName(child), text.string });
                    },
                    .Image => |img| {
                        std.debug.print("  child {s}: source={s}, fit={s}\n", .{ @tagName(child), img.source, @tagName(img.fit) });
                    },
                    else => {},
                }
            }
        },
        else => {},
    }

    // 错误路径演示: 未知类型 / 非法枚举值(fail-fast)
    if (parseWidget(&ctx, Value{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Border" } }, // 注册表里没有
    } })) |_| {
        std.debug.print("unexpected: 未知类型竟然通过了\n", .{});
    } else |e| {
        std.debug.print("fail-fast 演示: 未知类型 → error.{s} (注册表合法名: ", .{@errorName(e)});
        for (WidgetRegistry.names) |n| std.debug.print("{s} ", .{n});
        std.debug.print(")\n", .{});
    }
    const bad = Value{ .object = &.{ .{ .name = "type", .value = .{ .string = "Button" } }, .{ .name = "button_type", .value = .{ .string = "danger" } } } };
    if (parseWidget(&ctx, bad)) |_| {
        std.debug.print("unexpected: 小写枚举值竟然通过了\n", .{});
    } else |e| {
        std.debug.print("fail-fast 演示: 小写枚举值 → error.{s} (合法值: ", .{@errorName(e)});
        for (refl.EnumTable(ButtonType).names) |n| std.debug.print("{s} ", .{n});
        std.debug.print(")\n", .{});
    }
}

// ============================== 测试 ==============================

test "WidgetRegistry: 字符串创建控件并解析枚举/嵌套结构体字段" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var w = try parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Button" } },
        .{ .name = "text", .value = .{ .string = "保存" } },
        .{ .name = "button_type", .value = .{ .string = "Danger" } },
    } });
    defer destroyWidget(&ctx, &w);

    try std.testing.expect(w == .Button);
    try std.testing.expectEqualStrings("保存", w.Button.text);
    try std.testing.expectEqual(ButtonType.Danger, w.Button.button_type);
    try std.testing.expectEqual(IconPosition.Left, w.Button.icon_position); // 缺键 → 默认
}

test "嵌套结构体字段: tint 从对象解析" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var w = try parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Image" } },
        .{ .name = "tint", .value = .{ .object = &.{
            .{ .name = "r", .value = .{ .int = 10 } },
            .{ .name = "a", .value = .{ .int = 128 } },
        } } },
    } });
    defer destroyWidget(&ctx, &w);

    try std.testing.expectEqual(@as(u8, 10), w.Image.tint.r);
    try std.testing.expectEqual(@as(u8, 255), w.Image.tint.g); // 缺键 → 默认
    try std.testing.expectEqual(@as(u8, 128), w.Image.tint.a);
}

test "容器递归: children 经 parseSpecial 构建, deinit 释放" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var w = try parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "CanvasPanel" } },
        .{ .name = "children", .value = .{ .array = &.{
            .{ .object = &.{ .{ .name = "type", .value = .{ .string = "TextBlock" } }, .{ .name = "text", .value = .{ .string = "a" } } } },
            .{ .object = &.{ .{ .name = "type", .value = .{ .string = "TextBlock" } }, .{ .name = "text", .value = .{ .string = "b" } } } },
        } } },
    } });
    // destroyWidget 释放容器自持的 children 切片,
    // 再由 std.testing.allocator 的泄漏检查验证没有内存遗漏.
    defer destroyWidget(&ctx, &w);

    try std.testing.expectEqual(@as(usize, 2), w.CanvasPanel.children.len);
    try std.testing.expectEqualStrings("b", w.CanvasPanel.children[1].TextBlock.text);
}

test "slot 域: 与控件域同名判别键, 各自解析" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    const raw = try SlotRegistry.parseAndCreate(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "FlexibleSlot" } },
        .{ .name = "flex_grow", .value = .{ .int = 1 } },
        .{ .name = "align_self", .value = .{ .string = "Stretch" } },
    } });
    defer SlotRegistry.lookup("FlexibleSlot").?.destroy_fn(&ctx, raw);

    const s: *FlexibleSlot = @ptrCast(@alignCast(raw));
    try std.testing.expectEqual(@as(f32, 1), s.flex_grow);
    try std.testing.expectEqual(AlignSelf.Stretch, s.align_self);
}

test "parseWindow: 顶层结构 + root 控件树" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };
    var w = try parseWindow(&ctx, sampleWindow());
    try std.testing.expectEqualStrings("main_window", w.schema.name);
    try std.testing.expect(w.root == .HorizontalBox);
    try std.testing.expectEqual(@as(usize, 2), w.root.HorizontalBox.children.len);
    try std.testing.expect(w.root.HorizontalBox.children[0] == .Button);
    try std.testing.expectEqualStrings("确定", w.root.HorizontalBox.children[0].Button.text);
    destroyWidget(&ctx, &w.root);
}

test "fail-fast: 未知类型 / 未知键 / 小写枚举值" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };

    try std.testing.expectError(error.UnknownType, parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Border" } },
    } }));

    try std.testing.expectError(error.UnknownField, parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Button" } },
        .{ .name = "txet", .value = .{ .string = "拼错的键" } },
    } }));

    try std.testing.expectError(error.InvalidEnum, parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Button" } },
        .{ .name = "button_type", .value = .{ .string = "danger" } }, // 契约: 必须 "Danger"
    } }));
}

// ============================== 控件树 tick ==============================

/// 每帧 tick 上下文(时钟/帧号; 未来携带输入与布局脏标记)。
pub const TickCtx = struct {
    now_ms: u64 = 0,
    frame: u64 = 0,
};

/// 递归 tick 控件树: 容器递归子控件; 叶子暂无行为
/// (动画/布局/事件在未来 View 层接入, Part A §2.2 的 build 阶段)。
pub fn tickWidget(w: *Widget, ctx: *const TickCtx) void {
    switch (w.*) {
        .CanvasPanel => |*cp| {
            for (cp.children) |*c| tickWidget(c, ctx);
        },
        .HorizontalBox => |*hb| {
            for (hb.children) |*c| tickWidget(c, ctx);
        },
        .VerticalBox => |*vb| {
            for (vb.children) |*c| tickWidget(c, ctx);
        },
        .Grid => |*g| {
            for (g.children) |*c| tickWidget(c, ctx);
        },
        .StackPanel => |*sp| {
            for (sp.children) |*c| tickWidget(c, ctx);
        },
        else => {},
    }
}

test "Grid/StackPanel 解析: 子控件 slot 与 span" {
    var ctx = ParseCtx{ .allocator = std.testing.allocator };

    var w = try parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "Grid" } },
        .{ .name = "columns", .value = .{ .int = 2 } },
        .{ .name = "children", .value = .{ .array = &.{
            .{ .object = &.{
                .{ .name = "type", .value = .{ .string = "Button" } },
                .{ .name = "text", .value = .{ .string = "a" } },
                .{ .name = "slot", .value = .{ .object = &.{
                    .{ .name = "type", .value = .{ .string = "GridSlot" } },
                    .{ .name = "row", .value = .{ .int = 1 } },
                    .{ .name = "column", .value = .{ .int = 2 } },
                    .{ .name = "row_span", .value = .{ .int = 2 } },
                } } },
            } },
        } } },
    } });
    defer destroyWidget(&ctx, &w);
    try std.testing.expect(w == .Grid);
    try std.testing.expectEqual(@as(usize, 1), w.Grid.children.len);
    const st = w.Grid.children[0].Button.slot.?;
    try std.testing.expect(st == .GridSlot);
    try std.testing.expectEqual(@as(i32, 1), st.GridSlot.row);
    try std.testing.expectEqual(@as(i32, 2), st.GridSlot.column);
    try std.testing.expectEqual(@as(i32, 2), st.GridSlot.row_span);

    var sp = try parseWidget(&ctx, .{ .object = &.{
        .{ .name = "type", .value = .{ .string = "StackPanel" } },
        .{ .name = "children", .value = .{ .array = &.{
            .{ .object = &.{
                .{ .name = "type", .value = .{ .string = "TextBlock" } },
                .{ .name = "slot", .value = .{ .object = &.{
                    .{ .name = "type", .value = .{ .string = "StackSlot" } },
                    .{ .name = "offset", .value = .{ .array = &.{ .{ .float = 1.0 }, .{ .float = 2.0 } } } },
                } } },
            } },
        } } },
    } });
    defer destroyWidget(&ctx, &sp);
    try std.testing.expect(sp == .StackPanel);
    try std.testing.expectEqual(@as(usize, 1), sp.StackPanel.children.len);
    const sst = sp.StackPanel.children[0].TextBlock.slot.?;
    try std.testing.expect(sst == .StackSlot);
    try std.testing.expectEqual(@as(f32, 2.0), sst.StackSlot.offset[1]);
}
