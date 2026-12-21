//! Insight 入口 —— 阶段 0 里程碑:
//! 只做参数解析 + App 生命周期; 与具体平台后端完全解耦
//! (本文件与 application/ 均不 import 后端, 仅经 platform 抽象)。
//! 用法: zig build run [-- --smoke N] [--ui path] (默认 ui = asset/ui/open.json)
//! 交互: ESC / 关窗退出; `--smoke N` 跑 N 帧后自动退出(无人值守验证)。

const std = @import("std");
const app_mod = @import("application/app.zig");

pub fn main(init: std.process.Init) !void {
    var smoke_frames: u64 = 0;
    var ui_path: ?[]const u8 = "asset/ui/open.json";
    {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        var i: usize = 0;
        while (i + 1 < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--smoke")) {
                smoke_frames = std.fmt.parseInt(u64, args[i + 1], 10) catch 0;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--ui")) {
                ui_path = args[i + 1];
                i += 1;
            }
        }
    }

    var app: app_mod.App = undefined;
    try app.init(init.io, std.heap.page_allocator, .{
        .smoke_frames = smoke_frames,
        .ui_path = ui_path,
    });
    defer app.deinit();
    try app.run();
}
