//! Merak 控件树(UI 系统): JSON(root 节点)→ 控件树(经 infra 注册表反射创建),
//! 支持递归 tick 与树遍历/释放。窗口类经本模块持有并 tick 控件树(见 application/window_manager.zig)。

const std = @import("std");
const refl = @import("../infra/reflect.zig");
const registry = @import("../infra/registry.zig");

pub const WidgetTree = struct {
    allocator: std.mem.Allocator,
    root: *registry.Widget,

    /// 从 JSON 的 root 节点加载控件树(字符串借用源缓冲, 见 infra/json.zig)。
    pub fn load(allocator: std.mem.Allocator, v: refl.Value) !WidgetTree {
        var ctx = refl.ParseCtx{ .allocator = allocator };
        const w = try registry.parseWidget(&ctx, v);
        const ptr = try allocator.create(registry.Widget);
        ptr.* = w;
        return .{ .allocator = allocator, .root = ptr };
    }

    pub fn deinit(self: *WidgetTree) void {
        freeWidget(self.allocator, self.root);
        self.allocator.destroy(self.root);
    }

    pub fn tick(self: *WidgetTree, ctx: *const registry.TickCtx) void {
        registry.tickWidget(self.root, ctx);
    }

    /// 树节点总数。
    pub fn count(self: *const WidgetTree) usize {
        return countWidget(self.root);
    }
};

fn countWidget(w: *const registry.Widget) usize {
    var n: usize = 1;
    switch (w.*) {
        .CanvasPanel => |cp| {
            for (cp.children) |c| n += countWidget(&c);
        },
        .HorizontalBox => |hb| {
            for (hb.children) |c| n += countWidget(&c);
        },
        .VerticalBox => |vb| {
            for (vb.children) |c| n += countWidget(&c);
        },
        .Grid => |g| {
            for (g.children) |c| n += countWidget(&c);
        },
        .StackPanel => |sp| {
            for (sp.children) |c| n += countWidget(&c);
        },
        else => {},
    }
    return n;
}

/// 递归释放容器自持的 children 切片(叶控件无自持内存)。
fn freeWidget(allocator: std.mem.Allocator, w: *registry.Widget) void {
    switch (w.*) {
        .CanvasPanel => |cp| {
            for (cp.children) |*c| freeWidget(allocator, c);
            allocator.free(cp.children);
        },
        .HorizontalBox => |hb| {
            for (hb.children) |*c| freeWidget(allocator, c);
            allocator.free(hb.children);
        },
        .VerticalBox => |vb| {
            for (vb.children) |*c| freeWidget(allocator, c);
            allocator.free(vb.children);
        },
        .Grid => |g| {
            for (g.children) |*c| freeWidget(allocator, c);
            allocator.free(g.children);
        },
        .StackPanel => |sp| {
            for (sp.children) |*c| freeWidget(allocator, c);
            allocator.free(sp.children);
        },
        else => {},
    }
}
