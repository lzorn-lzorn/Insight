//! 平台无关输入事件(design.md Part A §6.7 契约)。
//! 后端契约: pub const EventPump = struct { pub fn poll(self: *EventPump, out: *InputEvent) bool; };
//! 不变量: 原始后端事件(SDL_Event 等)不得越过本层。
//!
//! 窗口关联: 除 quit(全局)外, 每个事件携带 .window(后端原生窗口 id 的 u64 形式),
//! 供 WindowRouter(见 window.zig)与 InputRouter 做多窗口路由/命中测试。
//! window = 0 表示无主事件(如后端无法提供时)。

pub const InputEvent = union(enum) {
    mouse_move: struct { window: u64, x: f32, y: f32, dx: f32, dy: f32 },
    mouse_button: struct { window: u64, button: u8, pressed: bool, clicks: u8 },
    mouse_wheel: struct { window: u64, x: f32, y: f32 },
    key: struct { window: u64, scancode: u32, mods: u32, pressed: bool, repeat: bool },
    /// 单码点输入(短输入/首码点)。
    text_input: struct { window: u64, codepoint: u21 },
    /// 完整输入串(IME 组合提交/长串), 指向后端内部缓冲。
    ime_commit: struct { window: u64, ptr: [*]const u8, len: usize },
    file_drop: struct { window: u64, path: [*:0]const u8 },
    focus: struct { window: u64, focused: bool },
    resized: struct { window: u64, w: u32, h: u32, scale: f32 },
    /// 窗口关闭请求(如点关闭按钮); 是否允许关闭由 WindowRouter.requestClose 回调决定。
    close_requested: struct { window: u64 },
    quit,
};

// 借用约定: ime_commit / file_drop 的有效期只到下一次 poll;
// 需要长期持有时立即拷贝(消费方是 InputRouter/WindowRouter, 同步消费)。
