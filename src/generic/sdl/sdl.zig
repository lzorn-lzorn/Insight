//! SDL3 后端口: generic 平台契约的 SDL 实现(经 build.zig 以 "backend" 模块注入)。
//! 原始绑定(bindings.zig)与 SDL_GPU 薄封装(gpu.zig)只在本后端内部使用, 不外泄。

const std = @import("std");
const c = @import("bindings.zig");

pub const Clock = @import("time.zig").Clock;
pub const EventPump = @import("events.zig").EventPump;
pub const Window = @import("window.zig").Window;
pub const Rhi = @import("rhi.zig").Rhi;
/// 音频暂不抽象(design.md Part E: SDL_AudioStream 已跨平台跨线程), 后端直用。
pub const audio = @import("audio.zig");

pub const Error = error{InitFailed} || @import("window.zig").Error || @import("rhi.zig").Error || audio.Error;

/// 平台初始化(组合根调用; 与 quit 成对)。子系统标志内聚在本后端。
pub fn init() Error!void {
    if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_EVENTS)) {
        std.debug.print("SDL_Init failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
        return error.InitFailed;
    }
}

pub fn quit() void {
    c.SDL_Quit();
}

pub fn lastError() []const u8 {
    return std.mem.span(c.SDL_GetError());
}

pub fn version() c_int {
    return c.SDL_GetVersion();
}

/// 组合根常用按键(最小常量面; 原始绑定保持私有不外泄)。
pub const SCANCODE_ESCAPE: u32 = @intCast(c.SDL_SCANCODE_ESCAPE);
