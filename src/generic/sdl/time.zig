//! SDL 后端时钟: generic/time.zig 契约的 SDL 实现。

const std = @import("std");
const c = @import("bindings.zig");
const time = @import("generic").time;

pub const Clock = struct {
    /// 单调纳秒: SDL_GetPerformanceCounter 换算, u128 中间量防溢出。
    pub fn now() time.Instant {
        const counter = c.SDL_GetPerformanceCounter();
        const freq = c.SDL_GetPerformanceFrequency();
        const ns = @as(u128, counter) * 1_000_000_000 / freq;
        return .{ .ns = @intCast(ns) };
    }

    pub fn ticks() u64 {
        return c.SDL_GetTicks();
    }
};
