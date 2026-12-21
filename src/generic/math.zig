//! generic 基础数学类型(供 window/rhi 等共享类型使用; 平台无关)。

/// 二维向量(f32; 窗口位置/pivot 等逻辑坐标)。
pub const Vector2f = struct {
    x: f32 = 0,
    y: f32 = 0,
};

/// 二维向量(i32; 像素坐标)。
pub const Vector2i = struct {
    x: i32 = 0,
    y: i32 = 0,
};
