//! SDL 后端事件泵: SDL_Event → generic InputEvent 映射(契约见 ../event.zig)。
//! 指针借用字段(ime_commit/file_drop)指向本结构内部缓冲, 有效期到下一次 poll。
//! 一个 SDL_EVENT_TEXT_INPUT 可能拆成两个 InputEvent(text_input 首码点 + ime_commit 整串),
//! 经 pending 队列依次发出。
//! 窗口类事件携带 SDL 的 windowID(u64), 供 WindowRouter 路由(见 ../window.zig)。

const std = @import("std");
const c = @import("bindings.zig");
const event = @import("generic").event;

pub const InputEvent = event.InputEvent;

// 事件类型常量(与 bindings 对齐, 统一 u32 便于 switch)。
const EV_QUIT: u32 = @intCast(c.SDL_EVENT_QUIT);
const EV_WINDOW_CLOSE_REQUESTED: u32 = @intCast(c.SDL_EVENT_WINDOW_CLOSE_REQUESTED);
const EV_KEY_DOWN: u32 = @intCast(c.SDL_EVENT_KEY_DOWN);
const EV_KEY_UP: u32 = @intCast(c.SDL_EVENT_KEY_UP);
const EV_TEXT_INPUT: u32 = @intCast(c.SDL_EVENT_TEXT_INPUT);
const EV_MOUSE_MOTION: u32 = @intCast(c.SDL_EVENT_MOUSE_MOTION);
const EV_MOUSE_BUTTON_DOWN: u32 = @intCast(c.SDL_EVENT_MOUSE_BUTTON_DOWN);
const EV_MOUSE_BUTTON_UP: u32 = @intCast(c.SDL_EVENT_MOUSE_BUTTON_UP);
const EV_MOUSE_WHEEL: u32 = @intCast(c.SDL_EVENT_MOUSE_WHEEL);
const EV_WINDOW_RESIZED: u32 = @intCast(c.SDL_EVENT_WINDOW_RESIZED);
const EV_WINDOW_PIXEL_SIZE_CHANGED: u32 = @intCast(c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED);
const EV_WINDOW_FOCUS_GAINED: u32 = @intCast(c.SDL_EVENT_WINDOW_FOCUS_GAINED);
const EV_WINDOW_FOCUS_LOST: u32 = @intCast(c.SDL_EVENT_WINDOW_FOCUS_LOST);
const EV_DROP_FILE: u32 = @intCast(c.SDL_EVENT_DROP_FILE);
const EV_DROP_TEXT: u32 = @intCast(c.SDL_EVENT_DROP_TEXT);

pub const EventPump = struct {
    /// SDL_EVENT_TEXT_INPUT 的完整串缓冲(ime_commit 指向这里)。
    text_buf: [4096]u8 = undefined,
    text_len: usize = 0,
    /// 拖放路径缓冲(file_drop 指向这里)。
    path_buf: [4096]u8 = undefined,
    /// 一个 SDL 事件拆成两个 InputEvent 时的挂起队列。
    pending: ?InputEvent = null,

    pub fn poll(self: *EventPump, out: *InputEvent) bool {
        if (self.pending) |p| {
            out.* = p;
            self.pending = null;
            return true;
        }
        var ev: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&ev)) {
            if (mapEvent(self, &ev, out)) return true;
        }
        return false;
    }
};

fn mapEvent(self: *EventPump, ev: *const c.SDL_Event, out: *InputEvent) bool {
    switch (ev.type) {
        EV_QUIT => {
            out.* = .quit;
            return true;
        },
        EV_WINDOW_CLOSE_REQUESTED => {
            out.* = .{ .close_requested = .{ .window = @intCast(ev.window.windowID) } };
            return true;
        },
        EV_KEY_DOWN, EV_KEY_UP => {
            out.* = .{ .key = .{
                .window = @intCast(ev.key.windowID),
                .scancode = @intCast(ev.key.scancode),
                .mods = @intCast(ev.key.mod),
                .pressed = ev.key.down,
                .repeat = ev.key.repeat,
            } };
            return true;
        },
        EV_TEXT_INPUT => {
            const s = std.mem.span(ev.text.text);
            const cp = std.unicode.utf8Decode(s) catch 0xFFFD;
            out.* = .{ .text_input = .{ .window = @intCast(ev.text.windowID), .codepoint = cp } };
            // 首码点之后还有内容: 完整串经 ime_commit 排队发出
            const first_len = std.unicode.utf8CodepointSequenceLength(s[0]) catch 1;
            if (first_len < s.len) {
                self.text_len = @min(s.len, self.text_buf.len);
                @memcpy(self.text_buf[0..self.text_len], s[0..self.text_len]);
                self.pending = .{ .ime_commit = .{
                    .window = @intCast(ev.text.windowID),
                    .ptr = @as([*]const u8, @ptrCast(&self.text_buf)),
                    .len = self.text_len,
                } };
            }
            return true;
        },
        EV_MOUSE_MOTION => {
            out.* = .{ .mouse_move = .{
                .window = @intCast(ev.motion.windowID),
                .x = ev.motion.x,
                .y = ev.motion.y,
                .dx = ev.motion.xrel,
                .dy = ev.motion.yrel,
            } };
            return true;
        },
        EV_MOUSE_BUTTON_DOWN, EV_MOUSE_BUTTON_UP => {
            out.* = .{ .mouse_button = .{
                .window = @intCast(ev.button.windowID),
                .button = ev.button.button,
                .pressed = ev.button.down,
                .clicks = ev.button.clicks,
            } };
            return true;
        },
        EV_MOUSE_WHEEL => {
            const flipped = ev.wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED;
            out.* = .{ .mouse_wheel = .{
                .window = @intCast(ev.wheel.windowID),
                .x = if (flipped) -ev.wheel.x else ev.wheel.x,
                .y = if (flipped) -ev.wheel.y else ev.wheel.y,
            } };
            return true;
        },
        EV_WINDOW_RESIZED, EV_WINDOW_PIXEL_SIZE_CHANGED => {
            const win = c.SDL_GetWindowFromID(ev.window.windowID);
            const scale = if (win) |w| c.SDL_GetWindowDisplayScale(w) else 1.0;
            out.* = .{ .resized = .{
                .window = @intCast(ev.window.windowID),
                .w = @intCast(ev.window.data1),
                .h = @intCast(ev.window.data2),
                .scale = scale,
            } };
            return true;
        },
        EV_WINDOW_FOCUS_GAINED => {
            out.* = .{ .focus = .{ .window = @intCast(ev.window.windowID), .focused = true } };
            return true;
        },
        EV_WINDOW_FOCUS_LOST => {
            out.* = .{ .focus = .{ .window = @intCast(ev.window.windowID), .focused = false } };
            return true;
        },
        EV_DROP_FILE, EV_DROP_TEXT => {
            const s = std.mem.span(ev.drop.data);
            const len = @min(s.len, self.path_buf.len - 1);
            @memcpy(self.path_buf[0..len], s[0..len]);
            self.path_buf[len] = 0;
            c.SDL_free(@ptrCast(@constCast(ev.drop.data))); // SDL3: drop 数据由调用方释放
            out.* = .{ .file_drop = .{
                .window = @intCast(ev.drop.windowID),
                .path = @as([*:0]const u8, @ptrCast(&self.path_buf)),
            } };
            return true;
        },
        else => return false, // 其余事件丢弃, 继续轮询
    }
}
