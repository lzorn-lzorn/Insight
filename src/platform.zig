//! 平台聚合根(组合点, 属主模块 src/): comptime 静态分派(零运行时开销, 无 vtable)。
//! 后端选择由 build.zig 以模块别名 "backend" 注入:
//!   zig build -Dbackend=sdl        → src/generic/sdl/sdl.zig
//!   zig build -Dbackend=headless   → src/generic/headless/headless.zig
//! 共享类型经模块别名 "generic" 注入(src/generic/generic.zig 聚合)。
//! 注意: 本文件不放 src/generic/ 下 —— generic 目录整体属于 "generic" 模块,
//! 而本文件需要同时引用 backend 与 generic 两个别名(0.17 规定一文件只属一个模块)。

pub const backend = @import("backend");
pub const generic = @import("generic");

pub const Clock = backend.Clock;
pub const EventPump = backend.EventPump;
pub const Window = backend.Window;
pub const Rhi = backend.Rhi;

// ---- 平台生命周期与组合根常量 ----
// 后端相关的最后一道封装: App 与 main 只碰 platform, 不认识具体后端。

pub fn init() !void {
    try backend.init();
}

pub fn quit() void {
    backend.quit();
}

pub fn version() i32 {
    return backend.version();
}

/// 常用按键(数值约定由后端统一, 见各后端 SCANCODE_ESCAPE)。
pub const SCANCODE_ESCAPE: u32 = backend.SCANCODE_ESCAPE;
