//! 窗口管理器(application 层): 全部窗口的注册 / 生命周期 / tick。
//! 窗口与控件均自 JSON 加载(design.md Part C 格式):
//!   JSON 文本 → infra.json(借用解析)→ refl.Value
//!     ├─ schema → gw.GenericWindow(平台窗口描述符; flags 13 个布尔键 → EnumSet)
//!     └─ root  → merak.WidgetTree(控件树, 经 infra 注册表反射创建)
//! 生命周期: createFromJson → 创建平台窗口 → RHI claim → 路由注册;
//! destroyWindow → 控件树释放 → 平台窗口销毁 → 路由注销。

const std = @import("std");
const platform = @import("../platform.zig");
const gw = platform.generic.window;
const event = platform.generic.event;
const refl = @import("../infra/reflect.zig");
const json = @import("../infra/json.zig");
const registry = @import("../infra/registry.zig");
const merak = @import("../merak/widget_tree.zig");

/// 一个被管理的窗口: 平台窗口 + 描述符 + 控件树(可选)。
pub const ManagedWindow = struct {
    id: u64,
    desc: gw.GenericWindow,
    platform: platform.Window,
    widgets: ?merak.WidgetTree = null,
};

pub const WindowManager = struct {
    allocator: std.mem.Allocator,
    /// 借用的 RHI 设备(App 拥有; 新窗口创建时经它 claim)。
    device: *platform.Rhi,
    /// JSON 结构分配区(字符串仍借用源缓冲)。
    arena: std.heap.ArenaAllocator,
    router: gw.WindowRouter = .{},
    windows: std.ArrayListUnmanaged(ManagedWindow) = .empty,

    pub fn init(self: *WindowManager, allocator: std.mem.Allocator, device: *platform.Rhi) void {
        self.allocator = allocator;
        self.device = device;
        self.arena = std.heap.ArenaAllocator.init(allocator);
        // 注意: 调用方以 `= undefined` 创建时结构体默认值不生效, 必须显式初始化。
        self.router = .{};
        self.windows = .empty;
    }

    pub fn deinit(self: *WindowManager) void {
        self.destroyAll();
        self.router.deinit(self.allocator);
        self.arena.deinit();
    }

    /// 从 JSON 文本创建窗口(返回平台窗口 id)。
    /// 注意: 解析字符串借用 src —— src 必须比窗口长寿(内嵌静态 JSON 天然满足)。
    pub fn createFromJson(self: *WindowManager, src: []const u8) !u64 {
        _ = self.arena.reset(.retain_capacity);
        const v = try json.parse(self.arena.allocator(), src);
        var desc = try parseWindowDesc(v);

        var tree: ?merak.WidgetTree = null;
        if (v.get("root")) |rv| {
            tree = try merak.WidgetTree.load(self.allocator, rv);
        }

        var win = try platform.Window.create(&desc);
        errdefer win.destroy();
        try self.device.claimWindow(&win);
        const id = win.id();
        try self.router.register(self.allocator, id, desc.events);
        errdefer self.router.unregister(id);

        try self.windows.append(self.allocator, .{
            .id = id,
            .desc = desc,
            .platform = win,
            .widgets = tree,
        });
        return id;
    }

    pub fn destroyWindow(self: *WindowManager, id: u64) void {
        for (self.windows.items, 0..) |*w, i| {
            if (w.id != id) continue;
            if (w.widgets) |*tree| tree.deinit();
            var mw = self.windows.orderedRemove(i);
            mw.platform.destroy();
            self.router.unregister(id);
            return;
        }
    }

    pub fn destroyAll(self: *WindowManager) void {
        while (self.windows.items.len > 0) {
            self.destroyWindow(self.windows.items[0].id);
        }
    }

    /// tick 全部窗口的控件树(每帧调用; ctx 携带时钟与帧号)。
    pub fn tickAll(self: *WindowManager, ctx: *const registry.TickCtx) void {
        for (self.windows.items) |*w| {
            if (w.widgets) |*tree| tree.tick(ctx);
        }
    }

    /// 窗口事件路由(转发 WindowRouter); 关闭请求请用 requestClose + destroyWindow。
    pub fn route(self: *WindowManager, ev: event.InputEvent) bool {
        return self.router.route(ev);
    }

    pub fn requestClose(self: *WindowManager, id: u64) bool {
        return self.router.requestClose(id);
    }

    pub fn count(self: *const WindowManager) usize {
        return self.windows.items.len;
    }

    pub fn windowAt(self: *WindowManager, i: usize) *ManagedWindow {
        return &self.windows.items[i];
    }

    /// 控件总数(全部窗口树节点; 验证/统计用)。
    pub fn widgetCount(self: *const WindowManager) usize {
        var n: usize = 0;
        for (self.windows.items) |w| {
            if (w.widgets) |*tree| n += tree.count();
        }
        return n;
    }
};

// ============================ JSON → GenericWindow ============================

fn asString(v: refl.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn asInt(v: refl.Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        else => null,
    };
}

fn asSize(v: refl.Value) ?gw.Size {
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.len < 2) return null;
    return .{ .width = @intCast(asInt(arr[0]) orelse return null), .height = @intCast(asInt(arr[1]) orelse return null) };
}

fn asPos(v: refl.Value) ?gw.Position {
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.len < 2) return null;
    const x = switch (arr[0]) {
        .float => |f| @as(f32, @floatCast(f)),
        .int => |i| @as(f32, @floatFromInt(i)),
        else => return null,
    };
    const y = switch (arr[1]) {
        .float => |f| @as(f32, @floatCast(f)),
        .int => |i| @as(f32, @floatFromInt(i)),
        else => return null,
    };
    return .{ .x = x, .y = y };
}

fn applyFlag(flags: *std.enums.EnumSet(gw.EWindowFlags), schema: refl.Value, key: []const u8, member: gw.EWindowFlags) void {
    const val = schema.get(key) orelse return; // 缺省 = schema 默认(见下播种)
    if (val == .bool) {
        if (val.bool) flags.insert(member) else flags.remove(member);
    }
}

/// Part C schema → GenericWindow(逐字段映射; 13 个布尔键合并进 EnumSet)。
/// 布尔键按 schema 默认值播种(缺省 true 的先插入), JSON 显式 false 才移除 ——
/// 例如 "visible" 缺省 true(创建后立即显示), 未写 visible 的窗口绝不能变隐藏。
fn parseWindowDesc(v: refl.Value) !gw.GenericWindow {
    var desc = gw.GenericWindow{};
    // schema 默认 true 的标志(minimizable/maximizable/resizable/closable/focusable/active/visible/decorated):
    inline for (.{ .is_minimizable, .is_maximizable, .is_resizable, .is_closable, .is_focusable, .is_active, .is_visible, .is_decorated }) |m| {
        desc.flags.insert(m);
    }
    // 默认 false 的标志(moveable/modal/always_on_top/transparent/fullscreen): 不播种。
    const schema = v.get("schema") orelse return desc;

    // JSON 的 "name" 是注册表键(字符串); GenericWindow.id 是运行时 u64,
    // 由 createFromJson 在平台窗口创建后以原生窗口 id 赋值。
    if (schema.get("title")) |t| {
        if (asString(t)) |s| desc.title = s;
    }
    if (schema.get("size")) |s| {
        if (asSize(s)) |sz| desc.size = sz;
    }
    if (schema.get("position")) |p| {
        if (asPos(p)) |pos| desc.pos = pos;
    }
    if (schema.get("min_size")) |s| {
        if (asSize(s)) |sz| desc.min_size = sz;
    }
    if (schema.get("max_size")) |s| {
        if (asSize(s)) |sz| desc.max_size = sz;
    }
    if (schema.get("zorder")) |z| {
        if (asInt(z)) |n| desc.zorder = @intCast(n);
    }
    if (schema.get("children_layout")) |cl| {
        if (asString(cl)) |s| {
            desc.children_layout = refl.EnumTable(gw.EChildrenLayout).parse(s) catch gw.EChildrenLayout.DontCare;
        }
    }
    if (schema.get("child_default_position")) |p| {
        if (asPos(p)) |pos| desc.child_default_position = pos;
    }
    if (schema.get("owned_default_position")) |p| {
        if (asPos(p)) |pos| desc.owned_default_position = pos;
    }

    applyFlag(&desc.flags, schema, "minimizable", .is_minimizable);
    applyFlag(&desc.flags, schema, "maximizable", .is_maximizable);
    applyFlag(&desc.flags, schema, "fullscreen", .is_fullscreen);
    applyFlag(&desc.flags, schema, "resizable", .is_resizable);
    applyFlag(&desc.flags, schema, "moveable", .is_moveable);
    applyFlag(&desc.flags, schema, "modal", .is_modal);
    applyFlag(&desc.flags, schema, "closable", .is_closable);
    applyFlag(&desc.flags, schema, "focusable", .is_focusable);
    applyFlag(&desc.flags, schema, "active", .is_active);
    applyFlag(&desc.flags, schema, "always_on_top", .is_always_on_top);
    applyFlag(&desc.flags, schema, "transparent", .is_transparent);
    applyFlag(&desc.flags, schema, "visible", .is_visible);
    applyFlag(&desc.flags, schema, "decorated", .is_decorated);

    // "events" 的 handler_id 字符串 → 回调的装配由 Merak 层的处理器注册表完成,
    // 本阶段 desc.events 保持空(回调由代码装配, 见 app.zig)。
    return desc;
}
