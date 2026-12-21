//! generic 平台抽象层的聚合模块根: 供 build.zig 以 "generic" 模块别名注入后端
//! (sdl/headless 的后端文件用 @import("generic").xxx 引用共享类型,
//! 避免相对路径越过各自模块根)。
//! 注意: 本文件不含 platform.zig —— platform.zig 是"前端"聚合根(注入 backend),
//! 由 src/ 主模块直接 @import("generic/platform.zig") 使用, 不参与后端依赖。

pub const time = @import("time.zig");
pub const event = @import("event.zig");
pub const window = @import("window.zig");
pub const rhi = @import("rhi.zig");
pub const math = @import("math.zig");
