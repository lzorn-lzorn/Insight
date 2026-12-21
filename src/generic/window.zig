//! 窗口接口约定: GenericWindow 描述符 + 窗口事件回调 + 事件路由 + 后端契约。
//!
//! 后端契约(实现同名类型, 经 platform.zig 注入):
//!   pub const Window = struct {
//!       pub fn create(desc: *const GenericWindow) Error!Window;  // 全描述符创建
//!       pub fn destroy(self: *Window) void;
//!       pub fn id(self: *const Window) u64;                      // 与 InputEvent.window 对齐
//!       pub fn sizeInPixels(self: *const Window) Size;           // 渲染坐标(HiDPI 后备缓冲)
//!       pub fn sizeInPoints(self: *const Window) Size;           // 逻辑坐标(输入/布局)
//!       pub fn displayScale(self: *const Window) f32;
//!       pub fn setTitle(self: *Window, title: [*:0]const u8) void;
//!       pub fn getTitle(self: *const Window) []const u8;
//!       pub fn minimize(self: *Window) void;
//!       pub fn maximize(self: *Window) void;
//!       pub fn restore(self: *Window) void;
//!   };
//! 不变量: 原生窗口句柄(SDL_Window*)不越过本层(design.md Part B 评审 2.1)。
//!
//! 事件流(窗口生命周期事件的路由路径):
//!   后端事件(带原生 windowID) → EventPump → InputEvent(带 .window) → WindowRouter
//!     → 按 id 直投对应 GenericWindow.events 回调; on_close 返回 false 可阻止关闭。
//!   输入类事件(键鼠/文本)不经过本路由 —— 由应用层 InputRouter(Part A §6.6)处理,
//!   但同样携带 .window 供命中测试区分窗口。

const std = @import("std");
const math = @import("math.zig");
const event = @import("event.zig");

pub const Size = struct { width: u32 = 0, height: u32 = 0 };
pub const Position = math.Vector2f;

// 子窗口布局: 当新的子窗口被创建时, 其默认的位置(枚举 ChildrenLayout):
pub const EChildrenLayout = enum {
    None, // 就放在 child_default_position
    DontCare, // 交给引擎自己决定
    FlexHorizontalLeft, // 放在上一个被创建子窗口的左边,  size.y = 父窗口的 size.y
    FlexHorizontalRight, // 放在上一个被创建子窗口的右边,  size.y = 父窗口的 size.y
    FlexVerticalTop, // 放在上一个被创建子窗口的上面,  size.x = 父窗口的 size.x
    FlexVerticalBottom, // 放在上一个被创建子窗口的下面,  size.x = 父窗口的 size.x
    TilingHorizontalLeft, // 网格布局, 水平向左延伸, 一行排满后换行
    TilingHorizontalRight, // 网格布局, 水平向右延伸, 一行排满后换行
    TilingVerticalTop, // 网格布局, 垂直向上延伸, 一列排满后换列
    TilingVerticalBottom, // 网格布局, 垂直向下延伸, 一列排满后换列
};

pub const EWindowFlags = enum {
    is_minimizable, // 是否可以最小化, 即有没有最小化按钮
    is_maximizable, // 是否可以最大化, 即有没有最大化按钮
    is_fullscreen, // 是否全屏窗口, 是则 size/decorated 无效
    is_resizable, // 是否可变大小
    is_moveable, // 窗口是否可以拖动
    is_modal, // 是否模态窗口: 创建后强制获得焦点并阻塞其他窗口, 无视 focusable
    is_closable, // 是否可关闭, 即有没有关闭按钮
    is_focusable, // 是否可获得焦点
    is_active, // 是否接受事件
    is_always_on_top, // 是否始终置顶
    is_transparent, // 是否透明窗口
    is_visible, // 创建后是否立即显示
    is_decorated, // 是否带有系统边框
};

/// 窗口事件回调集(userdata + 各回调; null = 未注册)。
/// 回调统一带 userdata 便于跨层经函数指针调用, 事件数据按需入参。
/// 与 Part C schema 的 "events" 键一一对应(on_open/on_close/on_focus/on_resize/
/// on_move/on_drop_file); JSON 层的 handler_id → 本结构由 Merak 层解析装配。
pub const WindowEvents = struct {
    userdata: ?*anyopaque = null,
    /// 窗口创建完成(backend create 成功后调用)。
    on_open: ?*const fn (userdata: ?*anyopaque) void = null,
    /// 关闭请求; 返回 false 阻止关闭(Part C: on_close 的处理器可返回 false 阻止关闭)。
    on_close: ?*const fn (userdata: ?*anyopaque) bool = null,
    /// 获得/失去焦点(focused=true 获得)。
    on_focus: ?*const fn (userdata: ?*anyopaque, focused: bool) void = null,
    /// 尺寸变化(逻辑点)+ DPI scale。
    on_resize: ?*const fn (userdata: ?*anyopaque, size: Size, scale: f32) void = null,
    /// 移动(逻辑点)。
    on_move: ?*const fn (userdata: ?*anyopaque, pos: Position) void = null,
    /// 文件/文本拖放(path 借用, 有效期到下一次 poll, 见 event.zig)。
    on_drop_file: ?*const fn (userdata: ?*anyopaque, path: [*:0]const u8) void = null,
};

/// 完整窗口描述(Part C schema 的 Zig 形态; children/owned 为结构递归引用)。
pub const GenericWindow = struct {
    id: u64 = 0, // 窗口唯一标识(注册表键), 供代码查找
    title: []const u8 = "", // 标题栏显示文本; 可被代码在运行时覆盖
    pos: Position = .{}, // 初始窗口位置, px; 字段缺省时由引擎居中
    child_default_position: Position = .{}, // 子窗口被创建时的相对坐标, px
    owned_default_position: Position = .{}, // 被持有窗口被创建时的相对坐标, px
    size: Size = .{},
    min_size: Size = .{}, // 最小尺寸, px; {0,0} 表示不限制
    max_size: Size = .{}, // 最大尺寸, px; {0,0} 表示不限制
    zorder: i32 = 0, // 全局 Z 序, 数值越大越靠上, 允许负值
    children_layout: EChildrenLayout = EChildrenLayout.DontCare,
    flags: std.enums.EnumSet(EWindowFlags) = .{},
    children: []const GenericWindow = &.{}, // 子窗口(渲染被父裁剪; 独立事件路由/焦点)
    owned: []const GenericWindow = &.{}, // 持有窗口(生命周期绑定; Z 序永远在持有者上方)
    events: WindowEvents = .{}, // 窗口事件回调
};

/// 窗口事件路由: 后端事件(带 .window)→ 对应窗口回调。
/// 路由规则(Part C 子窗口/持有窗口 + Part A §6.6 输入路由):
///   - 事件按 InputEvent.window 直投对应窗口; 无主事件(window=0)投焦点窗口;
///   - 焦点唯一: setFocused 切换(模态窗口应一直持有焦点, 由上层保证);
///   - on_close 返回 false 阻止关闭(route 返回 true 表示事件被消费, 调用方据此放弃 destroy);
///   - 未注册回调的事件静默丢弃; 键鼠/文本等输入事件不经本路由(InputRouter 负责)。
pub const WindowRouter = struct {
    const Entry = struct {
        id: u64,
        events: WindowEvents,
        focused: bool = false,
    };
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    focused_id: u64 = 0,

    pub fn register(self: *WindowRouter, allocator: std.mem.Allocator, id: u64, events: WindowEvents) !void {
        try self.entries.append(allocator, .{ .id = id, .events = events });
    }

    pub fn unregister(self: *WindowRouter, id: u64) void {
        for (self.entries.items, 0..) |e, i| {
            if (e.id == id) {
                if (self.focused_id == id) self.focused_id = 0;
                _ = self.entries.orderedRemove(i);
                return;
            }
        }
    }

    pub fn deinit(self: *WindowRouter, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    pub fn setFocused(self: *WindowRouter, id: u64) void {
        self.focused_id = id;
        for (self.entries.items) |*e| e.focused = (e.id == id);
    }

    fn find(self: *WindowRouter, id: u64) ?*Entry {
        for (self.entries.items) |*e| {
            if (e.id == id) return e;
        }
        return null;
    }

    /// 处理关闭请求: 调用对应窗口的 on_close; 返回 true = 允许关闭
    /// (未注册回调时默认允许)。close_requested 事件不经过 route(), 由应用层显式调用本方法。
    pub fn requestClose(self: *WindowRouter, window_id: u64) bool {
        const e = self.find(window_id) orelse return true;
        return if (e.events.on_close) |cb| cb(e.events.userdata) else true;
    }

    /// 投递一个 InputEvent 到对应窗口; 返回 true = 事件有主并被消费。
    /// close_requested 与 quit 上抛(false), 由应用层决定关闭/退出流程。
    pub fn route(self: *WindowRouter, ev: event.InputEvent) bool {
        switch (ev) {
            .focus => |f| {
                const e = self.find(f.window) orelse return false;
                self.setFocused(if (f.focused) f.window else 0);
                if (e.events.on_focus) |cb| cb(e.events.userdata, f.focused);
                return true;
            },
            .resized => |r| {
                const e = self.find(r.window) orelse return false;
                if (e.events.on_resize) |cb| cb(e.events.userdata, .{ .width = r.w, .height = r.h }, r.scale);
                return true;
            },
            .file_drop => |d| {
                const e = self.find(d.window) orelse return false;
                if (e.events.on_drop_file) |cb| cb(e.events.userdata, d.path);
                return true;
            },
            // 输入类事件: 由应用层 InputRouter 处理(命中测试/焦点栈), 本路由不消费。
            .mouse_move, .mouse_button, .mouse_wheel, .key, .text_input, .ime_commit => return false,
            // 关闭请求/全局退出: 上抛应用层(requestClose / 退出流程)。
            .close_requested, .quit => return false,
        }
    }
};

// 命名提醒: EWindowFlags 成员为 snake_case(is_*), 与 design.md Part C 的
// "枚举值 PascalCase"反射契约不一致 —— 本枚举只作窗口标志位集合(EnumSet),
// 不进入 infra 反射注册表; 若将来需经 EnumTable 注册, 先统一命名。
