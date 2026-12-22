//! Application 组合根(design.md Part B 评审 3 问题 2 / Part A §2.1):
//! 拥有 RHI 设备、窗口管理器(全部窗口 + 控件树)、事件泵、时钟与主循环。
//!
//! 后端解耦: 本文件只经 platform 抽象使用平台能力, 不认识任何具体后端。
//! 窗口与控件全部自 JSON 加载(见 window_manager.zig 与 demo_window_json)。
//!
//! 帧管线(Part A §2.2): 输入 → 路由 → tick 全部窗口的控件树 → 逐窗口渲染 → submit。

const std = @import("std");
const platform = @import("../platform.zig");
const time = platform.generic.time;
const event = platform.generic.event;
const rhi = platform.generic.rhi;
const registry = @import("../infra/registry.zig");
const wm = @import("window_manager.zig");
const ui = @import("../renderer/ui_renderer.zig");

pub const Config = struct {
    debug_gpu: bool = true,
    /// > 0: 跑满 N 帧后自动退出(无人值守验证)。
    smoke_frames: u64 = 0,
    fixed_step_hz: f64 = 60.0,
    /// 窗口 JSON 文件路径(design.md Part C 格式); null = 使用内嵌演示 JSON。
    ui_path: ?[]const u8 = null,
};

/// 演示窗口 JSON: schema(窗口描述)+ root(控件树), 全经 JSON 加载。
const demo_window_json =
    \\{
    \\    "version": 1,
    \\    "schema": {
    \\        "name": "main_window",
    \\        "title": "Insight",
    \\        "size": [1280, 720],
    \\        "resizable": true,
    \\        "always_on_top": false,
    \\        "children_layout": "DontCare"
    \\    },
    \\    "root": {
    \\        "type": "HorizontalBox",
    \\        "children": [
    \\            { "type": "Button", "text": "确定", "button_type": "Primary", "on_click": "OnSaveClicked" },
    \\            { "type": "TextBlock", "text": "hello world", "font_size": 20 }
    \\        ]
    \\    }
    \\}
    \\
;

pub const App = struct {
    allocator: std.mem.Allocator,
    config: Config,

    device: platform.Rhi,
    manager: wm.WindowManager,
    renderer: ui.UiRenderer,
    pump: platform.EventPump,
    /// 从 ui_path 读入的文件缓冲(解析结果借用它; 比管理器长寿)。
    file_buf: ?[]u8 = null,
    /// 资产根目录(图片 source 相对它解析: asset/ui/open.json → asset)。
    asset_root: []const u8 = "asset",
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    hovered_widget: usize = 0,
    pressed_widget: usize = 0,
    last_now: time.Instant = .{ .ns = 0 },
    fixed: time.FixedStep = .{},
    frames: u64 = 0,
    running: bool = false,

    /// 初始化(调用方: `var app: App = undefined; try app.init(...); defer app.deinit();`)。
    pub fn init(self: *App, io: std.Io, allocator: std.mem.Allocator, config: Config) !void {
        try platform.init();
        errdefer platform.quit();

        self.allocator = allocator;
        self.config = config;
        self.fixed = .{ .step_seconds = 1.0 / config.fixed_step_hz };
        // 注意: `var app: App = undefined` 时结构体默认值不生效, 未赋值的字段必须显式初始化。
        self.pump = .{};
        self.frames = 0;
        self.running = false;

        self.device = try platform.Rhi.create(config.debug_gpu);
        errdefer self.device.destroy();

        self.manager.init(allocator, &self.device);
        errdefer self.manager.deinit();

        // 窗口 JSON: 优先文件(ui_path), 否则内嵌演示文本。
        var src: []const u8 = demo_window_json;
        if (config.ui_path) |path| {
            self.file_buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |e| {
                std.debug.print("无法读取窗口 JSON '{s}': {s}\n", .{ path, @errorName(e) });
                return e;
            };
            errdefer allocator.free(self.file_buf.?);
            src = self.file_buf.?;
        }

        // 窗口与控件全部经 JSON 加载。
        const id = try self.manager.createFromJson(src);
        errdefer self.manager.destroyWindow(id);

        std.debug.print("window loaded from json: id={d}, windows={d}, widgets={d}\n", .{
            id, self.manager.count(), self.manager.widgetCount(),
        });

        // 资产根: 由 ui_path 推导(asset/ui/open.json → asset), 否则默认 asset。
        if (config.ui_path) |p| {
            if (std.fs.path.dirname(p)) |d1| {
                if (std.fs.path.dirname(d1)) |d2| self.asset_root = d2;
            }
        }
        // 交换链参数: smoke 模式用 immediate 呈现(无人值守验证, 避免 vsync 阻塞);
        // 交互模式用 mailbox(不支持时回落 vsync)。
        const mode: rhi.PresentMode = if (config.smoke_frames != 0) .immediate else .mailbox;
        for (0..self.manager.count()) |i| {
            const w = self.manager.windowAt(i);
            if (!self.device.setSwapchainParameters(&w.platform, .{ .present_mode = mode })) {
                if (mode == .mailbox) _ = self.device.setSwapchainParameters(&w.platform, .{ .present_mode = .vsync });
            }
        }

        const win0 = self.manager.windowAt(0);
        // 注意: 不能对 self.renderer 挂 errdefer —— 失败时该字段仍是 undefined,
        // deinit 未初始化结构体会导致挂死; UiRenderer.init 内部已保证失败时自行清理。
        self.renderer = try ui.UiRenderer.init(allocator, io, &self.device, &win0.platform, self.asset_root);

        self.running = true;
    }

    pub fn deinit(self: *App) void {
        self.renderer.deinit();
        self.manager.deinit();
        if (self.file_buf) |buf| self.allocator.free(buf);
        self.device.destroy();
        platform.quit();
    }

    pub fn requestQuit(self: *App) void {
        self.running = false;
    }

    /// 主循环: 事件 → 路由 → 固定步进 → tick 全部窗口控件树 → 逐窗口渲染 → submit。
    pub fn run(self: *App) !void {
        const t0 = platform.Clock.ticks();
        std.debug.print("platform version {d} | GPU driver: {s} | smoke {d} frames (ESC 退出)\n", .{
            platform.version(), self.device.driver(), self.config.smoke_frames,
        });
        self.last_now = platform.Clock.now();

        while (self.running) {
            self.pollEvents();
            if (!self.running) break;

            const now = platform.Clock.now();
            _ = self.fixed.tick(now.since(self.last_now).seconds(), 4);
            self.last_now = now;

            // tick 全部窗口的控件树(动画/布局未来在此消费固定步进)。
            self.manager.tickAll(&.{ .now_ms = platform.Clock.ticks(), .frame = self.frames });

            // 逐窗口渲染: 每个被管理窗口独立 swapchain + 独立控件树绘制。
            self.renderer.beginFrame();
            for (0..self.manager.count()) |wi| {
                const w = self.manager.windowAt(wi);
                const pt = w.platform.sizeInPoints();
                var scale = w.platform.displayScale();
                if (scale <= 0.1) scale = 1.0;
                if (w.widgets) |*tree| {
                    self.renderer.prepare(w.id, .{ .w = @floatFromInt(pt.width), .h = @floatFromInt(pt.height) }, scale, tree.root) catch |e| {
                        std.debug.print("UI prepare 失败: {s}\n", .{@errorName(e)});
                        continue;
                    };
                } else continue;
                const frame = self.device.beginFrame(&w.platform) orelse continue;
                self.renderer.render(frame);
                self.device.submit(frame.cmd);
            }
            self.frames += 1;

            if (self.config.smoke_frames != 0 and self.frames >= self.config.smoke_frames) self.running = false;
        }

        const elapsed_ms = platform.Clock.ticks() - t0;
        const avg_ms = @as(f64, @floatFromInt(elapsed_ms)) / @as(f64, @floatFromInt(@max(self.frames, 1)));
        std.debug.print("done: {d} frames in {d} ms ({d:.2} ms/frame)\n", .{ self.frames, elapsed_ms, avg_ms });
    }

    /// 事件分发: 窗口生命周期事件经 WindowManager 路由;
    /// 关闭请求经 on_close 否决; 无窗口可关时退出; 输入类事件留给未来 InputRouter/View。
    fn pollEvents(self: *App) void {
        var ev: event.InputEvent = undefined;
        while (self.pump.poll(&ev)) {
            if (self.manager.route(ev)) continue;
            switch (ev) {
                .quit => self.running = false,
                .close_requested => |cr| {
                    if (self.manager.requestClose(cr.window)) {
                        self.manager.destroyWindow(cr.window);
                        if (self.manager.count() == 0) self.running = false; // 最后一个窗口关闭 → 退出
                    }
                },
                .key => |k| {
                    if (k.scancode == platform.SCANCODE_ESCAPE and k.pressed) self.running = false;
                },
                .mouse_move => |m| {
                    self.mouse_x = m.x;
                    self.mouse_y = m.y;
                    const h = self.renderer.hitTest(m.window, m.x, m.y);
                    self.hovered_widget = if (h) |r| r.widget else 0;
                    self.renderer.setPointer(self.hovered_widget, self.pressed_widget);
                },
                .mouse_button => |mb| {
                    if (mb.button == 1) { // 左键
                        if (mb.pressed) {
                            const h = self.renderer.hitTest(mb.window, self.mouse_x, self.mouse_y);
                            self.pressed_widget = if (h) |r| r.widget else 0;
                            if (h) |r| self.dispatchHandler(mb.window, r.handler);
                        } else {
                            self.pressed_widget = 0;
                        }
                        self.renderer.setPointer(self.hovered_widget, self.pressed_widget);
                    }
                },
                else => {},
            }
        }
    }

    /// 查找被管理窗口(按 id)。
    fn findWindow(self: *App, id: u64) ?*wm.ManagedWindow {
        for (0..self.manager.count()) |i| {
            const w = self.manager.windowAt(i);
            if (w.id == id) return w;
        }
        return null;
    }

    /// 控件 on_click 处理器分发(JSON 里的 handler id → 内置动作)。
    fn dispatchHandler(self: *App, window_id: u64, handler: []const u8) void {
        if (std.mem.eql(u8, handler, "OnClose")) {
            if (self.manager.requestClose(window_id)) {
                self.manager.destroyWindow(window_id);
                if (self.manager.count() == 0) self.running = false;
            }
        } else if (std.mem.eql(u8, handler, "OnMinimize")) {
            if (self.findWindow(window_id)) |w| w.platform.minimize();
        } else if (std.mem.eql(u8, handler, "OnMaximize")) {
            if (self.findWindow(window_id)) |w| w.platform.maximize();
        } else if (std.mem.eql(u8, handler, "OnRestore")) {
            if (self.findWindow(window_id)) |w| w.platform.restore();
        } else {
            std.debug.print("button clicked: {s} (window {d})\n", .{ handler, window_id });
        }
    }
};
