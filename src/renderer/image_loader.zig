//! 异步图片解码(M3): 单工作线程 + 自旋锁队列(0.17 std 无条件变量)。
//! 主线程 submit → 工作线程读文件 + PNG 解码 → 主线程每帧 drain 结果建纹理。

const std = @import("std");
const png = @import("../infra/png.zig");

pub const Request = struct { id: u64, path: []const u8 }; // path 所有权归 loader
pub const Result = struct { id: u64, ok: bool, w: u32 = 0, h: u32 = 0, pixels: []u8 = &.{} }; // pixels 所有权归接收方

pub const Loader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: std.atomic.Mutex = .unlocked,
    queue: std.ArrayListUnmanaged(Request) = .empty,
    results: std.ArrayListUnmanaged(Result) = .empty,
    running: std.atomic.Value(bool),
    thread: ?std.Thread = null,

    /// 堆分配返回 *Loader: 工作线程持有 self 指针, 值拷贝返回会让线程拿到
    /// 指向 init 局部变量的悬垂指针(与 FontSet 同一类坑)。
    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Loader {
        const self = try allocator.create(Loader);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .running = std.atomic.Value(bool).init(true),
        };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn deinit(self: *Loader) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
        for (self.queue.items) |r| self.allocator.free(r.path);
        self.queue.deinit(self.allocator);
        for (self.results.items) |r| {
            if (r.pixels.len > 0) self.allocator.free(r.pixels);
        }
        self.results.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn submit(self: *Loader, id: u64, path: []const u8) !void {
        const dup = try self.allocator.dupe(u8, path);
        self.lockSpin();
        defer self.unlockSpin();
        try self.queue.append(self.allocator, .{ .id = id, .path = dup });
    }

    /// 取出已完成结果(内容所有权转移给调用方)。
    pub fn drain(self: *Loader, out: *std.ArrayListUnmanaged(Result)) void {
        self.lockSpin();
        defer self.unlockSpin();
        out.appendSlice(self.allocator, self.results.items) catch {
            // 无法转移时丢弃结果并释放其像素
            for (self.results.items) |r| {
                if (r.pixels.len > 0) self.allocator.free(r.pixels);
            }
            self.results.clearRetainingCapacity();
            return;
        };
        self.results.clearRetainingCapacity();
    }

    fn lockSpin(self: *Loader) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlockSpin(self: *Loader) void {
        self.lock.unlock();
    }
};

fn workerMain(loader: *Loader) void {
    while (loader.running.load(.acquire)) {
        var req: ?Request = null;
        {
            loader.lockSpin();
            if (loader.queue.items.len > 0) {
                req = loader.queue.orderedRemove(0);
            }
            loader.unlockSpin();
        }
        const r = req orelse {
            std.Io.sleep(loader.io, std.Io.Duration.fromMilliseconds(2), .awake) catch {};
            continue;
        };
        var result = Result{ .id = r.id, .ok = false };
        const data = std.Io.Dir.cwd().readFileAlloc(loader.io, r.path, loader.allocator, .limited(64 << 20)) catch null;
        if (data) |d| {
            if (png.decode(loader.allocator, d)) |img| {
                result = .{ .id = r.id, .ok = true, .w = img.width, .h = img.height, .pixels = img.pixels };
            } else |_| {}
            loader.allocator.free(d);
        }
        loader.allocator.free(r.path);
        {
            loader.lockSpin();
            loader.results.append(loader.allocator, result) catch {
                if (result.pixels.len > 0) loader.allocator.free(result.pixels);
            };
            loader.unlockSpin();
        }
    }
}
