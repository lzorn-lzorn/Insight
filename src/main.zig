//! Insight 入口 —— 阶段 0 里程碑：
//! SDL3 绑定 + SDL_GPU 基础流程（设备 → swapchain → render pass 清屏 → 提交 → 事件循环）。
//! 交互：ESC / 关窗退出；`--smoke N` 跑 N 帧后自动退出（用于无人值守验证）。

const std = @import("std");
const sdl = @import("platform/sdl3.zig");
const c = sdl.c;

pub fn main(init: std.process.Init) !void {
    var smoke_frames: u64 = 0;
    {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        var i: usize = 0;
        while (i + 1 < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--smoke")) {
                smoke_frames = std.fmt.parseInt(u64, args[i + 1], 10) catch 0;
                break;
            }
        }
    }

    var ctx = try sdl.Context.init(c.SDL_INIT_VIDEO | c.SDL_INIT_EVENTS);
    defer ctx.deinit();

    var window = try sdl.Window.create("Insight - SDL_GPU 基础流程", 1280, 720, c.SDL_WINDOW_RESIZABLE);
    defer window.destroy();

    var gpu = try sdl.Gpu.create(true);
    defer gpu.destroy();

    const px = window.sizeInPixels();
    std.debug.print("SDL versionnum {d} | GPU driver: {s} | window {d}x{d} | smoke {d} frames (ESC 退出)\n", .{
        c.SDL_GetVersion(), gpu.driver(), px.w, px.h, smoke_frames,
    });

    try gpu.claimWindow(&window);

    const t0 = c.SDL_GetTicks();
    var frames: u64 = 0;
    var running = true;

    while (running) {
        var ev: sdl.Event = undefined;
        while (sdl.pollEvent(&ev)) {
            switch (ev.type) {
                sdl.EV_QUIT => running = false,
                sdl.EV_KEY_DOWN => {
                    if (ev.key.scancode == sdl.SCANCODE_ESCAPE) running = false;
                },
                else => {},
            }
        }
        if (!running) break;

        const frame = gpu.beginFrame(&window) orelse continue;

        // 动画清屏颜色：颜色随时间变化即证明每帧 pass/submit 真实发生。
        const t: f32 = @as(f32, @floatFromInt(frames)) * 0.02;
        const color = c.SDL_FColor{
            .r = 0.5 + 0.45 * std.math.sin(t),
            .g = 0.5 + 0.45 * std.math.sin(t + 2.0943951),
            .b = 0.5 + 0.45 * std.math.sin(t + 4.1887902),
            .a = 1.0,
        };
        sdl.clearPass(frame.cmd, frame.swapchain, color);
        gpu.submit(frame.cmd);
        frames += 1;

        if (smoke_frames != 0 and frames >= smoke_frames) running = false;
    }

    const elapsed_ms = c.SDL_GetTicks() - t0;
    const avg_ms = @as(f64, @floatFromInt(elapsed_ms)) / @as(f64, @floatFromInt(@max(frames, 1)));
    std.debug.print("done: {d} frames in {d} ms ({d:.2} ms/frame)\n", .{ frames, elapsed_ms, avg_ms });
}
