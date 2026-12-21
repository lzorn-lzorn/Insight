//! 平台时钟的接口约定 + 后端无关的共享逻辑(generic 平台抽象层)。
//! 后端契约(实现同名类型, 经 platform.zig 注入):
//!   pub const Clock = struct {
//!       pub fn now() time.Instant;    // 单调钟(纳秒), 保证单调递增
//!       pub fn ticks() u64;           // 粗粒度毫秒(动画/超时/取消轮询用)
//!   };

const std = @import("std");

pub const Instant = struct {
    ns: u64,

    pub fn since(self: Instant, earlier: Instant) Duration {
        return .{ .ns = self.ns - earlier.ns };
    }
};

pub const Duration = struct {
    ns: u64,

    pub fn seconds(self: Duration) f64 {
        return @as(f64, @floatFromInt(self.ns)) / 1_000_000_000.0;
    }
    pub fn secondsF32(self: Duration) f32 {
        return @as(f32, @floatCast(self.seconds()));
    }
};

/// 固定步进累加器: 帧时间可变, 逻辑按固定 dt 步进(动画/物理/EditorView 计时都用它)。
pub const FixedStep = struct {
    accumulator: f64 = 0,
    step_seconds: f64 = 1.0 / 60.0,

    /// 累加真实帧时间, 返回本帧应执行的固定步数(0..max_steps; 落后太多时丢弃积压防死亡螺旋)。
    pub fn tick(self: *FixedStep, frame_seconds: f64, max_steps: u32) u32 {
        self.accumulator += frame_seconds;
        var n: u32 = 0;
        while (self.accumulator >= self.step_seconds and n < max_steps) : (n += 1) {
            self.accumulator -= self.step_seconds;
        }
        if (n == max_steps) self.accumulator = 0;
        return n;
    }
};

test "FixedStep: 正常步进 / 上限保护" {
    var step = FixedStep{ .step_seconds = 1.0 / 60.0 };
    try std.testing.expectEqual(@as(u32, 3), step.tick(3.0 / 60.0, 10));
    try std.testing.expectEqual(@as(u32, 0), step.tick(0.5 / 60.0, 10));
    try std.testing.expectEqual(@as(u32, 4), step.tick(100.0, 4)); // 落后太多 → 截断且清空积压
    try std.testing.expectEqual(@as(u32, 0), step.tick(0.0, 4));
}
