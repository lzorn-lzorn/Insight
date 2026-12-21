//! SDL 音频薄封装(generic/sdl 后端内部; 暂不抽象, 后端直用)。
//!
//! 覆盖 design.md Part A §3.6 需要的宿主侧原语: 播放设备 + 音频流
//! (SDL_AudioStream 跨线程 put/get 安全, 内核把 PCM ring 灌进流即可)。
//! 不含任何 UI/文档逻辑。

const std = @import("std");
const c = @import("bindings.zig");

pub const Error = error{ AudioOpenFailed, AudioStreamCreationFailed };

pub const DEFAULT_PLAYBACK: c.SDL_AudioDeviceID = c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK;

/// 期望的音频格式(打开后 SDL 可能采用邻近格式, 由流做重采样).
pub const Spec = struct {
    format: c.SDL_AudioFormat = @intCast(c.SDL_AUDIO_F32),
    channels: c_int = 2,
    freq: c_int = 48000,
};

fn toC(s: Spec) c.SDL_AudioSpec {
    return .{ .format = s.format, .channels = s.channels, .freq = s.freq };
}

/// 播放设备(RAII).
pub const Device = struct {
    id: c.SDL_AudioDeviceID,

    /// 打开默认播放设备; spec 为期望格式(实际格式可再经 AudioStream 转换).
    pub fn openPlayback(spec: Spec) Error!Device {
        var s = toC(spec);
        const id = c.SDL_OpenAudioDevice(DEFAULT_PLAYBACK, &s);
        if (id == 0) {
            std.debug.print("SDL_OpenAudioDevice failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.AudioOpenFailed;
        }
        return .{ .id = id };
    }

    pub fn close(self: *Device) void {
        c.SDL_CloseAudioDevice(self.id);
        self.id = 0;
    }
};

/// 音频流: 源格式 → 设备格式 的自动重采样 + 跨线程安全队列.
pub const Stream = struct {
    ptr: *c.SDL_AudioStream,

    pub fn create(src: Spec, dst: Spec) Error!Stream {
        var s = toC(src);
        var d = toC(dst);
        const stream = c.SDL_CreateAudioStream(&s, &d) orelse {
            std.debug.print("SDL_CreateAudioStream failed: {s}\n", .{std.mem.span(c.SDL_GetError())});
            return error.AudioStreamCreationFailed;
        };
        return .{ .ptr = stream };
    }

    /// 向流写入 PCM(解码线程可安全调用; 队列满返回 false, 调用方做欠载策略).
    pub fn put(self: *Stream, data: []const u8) bool {
        return c.SDL_PutAudioStreamData(self.ptr, data.ptr, @intCast(data.len));
    }

    /// 从流读出已转换的 PCM; 返回实际字节数.
    pub fn get(self: *Stream, out: []u8) usize {
        const n = c.SDL_GetAudioStreamData(self.ptr, out.ptr, @intCast(out.len));
        return if (n < 0) 0 else @intCast(n);
    }

    pub fn destroy(self: *Stream) void {
        c.SDL_DestroyAudioStream(self.ptr);
        self.ptr = undefined;
    }
};
