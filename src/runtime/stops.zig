//! Finds the calls that had not returned when the coverage was written.
//!
//! zig-cov works out most lines from the control flow: what every path from a
//! block that ran passes through ran too. That holds only for a call that
//! finished. A panic, `exit` in a helper or a signal leaves functions half way,
//! and nothing in the counters says so. The stack does: each such function has
//! the address where it would go on in the frame of what it called, or in the
//! registers the signal saved.
//!
//! Only the stack of the thread that writes is read, every word of it that
//! could be an address in instrumented code. That needs no frame pointers and
//! no unwind tables. A word left over from an earlier call is taken too, which
//! can only leave more lines not settled. With any other thread alive, or from
//! a stack that is not the startup thread's, the calls are not known.
//!
//! Async-signal-safe: system calls only, and memory is read with calls that
//! fail where a plain load would fault.

const builtin = @import("builtin");
const std = @import("std");

/// Code of a function past its last counter is at most this long, or is missed.
const slack = 1 << 20;

/// The range of addresses taken.
var text: [2]usize = .{ 0, 0 };
/// The stack of the thread that called `prepare`, low and high.
var stack: [2]usize = .{ 0, 0 };
/// Set in a forked child whose parent had other threads: their calls are in the
/// counters it inherits, and their stacks are not.
var lost_threads: bool = false;
/// Public for the tests, which fork and then call the child's handler.
pub var others_at_fork: bool = false;

var slots: [1 << 14]usize = @splat(0);
var list: [1 << 13]usize = undefined;
var len: usize = 0;

/// Call once at startup, on the main thread, with the addresses of all
/// instrumented blocks.
pub fn prepare(pcs: []const usize) void {
    var low: usize = std.math.maxInt(usize);
    var high: usize = 0;
    for (pcs) |pc| {
        if (pc <= 1) continue; // a block the linker discarded
        low = @min(low, pc);
        high = @max(high, pc);
    }
    if (low <= high) text = .{ low, high +| slack };
    stack = os.stackBounds() orelse .{ 0, 0 };
}

/// To call just before a fork, and then in the child.
pub fn beforeFork() void {
    others_at_fork = !alone(fork_wait_ns);
}
pub fn inChild() void {
    lost_threads = lost_threads or others_at_fork;
}
/// Whether the calls of this process can never be known, being a child of one
/// that had other threads.
pub fn lostThreads() bool {
    return lost_threads;
}

/// How long to wait for other threads to be gone, as the process ends and at a
/// fork. A fork does it again and again in a process whose threads stay.
const wait_ns = 10 * std.time.ns_per_ms;
const fork_wait_ns = std.time.ns_per_ms;

/// Whether the calling thread is the only one. A joined thread can stay listed
/// for a moment after `join` returns, so the others get `limit` to be gone.
fn alone(limit: u64) bool {
    const start = now() orelse return os.alone();
    while (true) {
        if (os.alone()) return true;
        const t = now() orelse return false;
        if (t -| start >= limit) return false;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
    }
}

fn now() ?u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return null;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The addresses where the calls that had not returned would have gone on, in no
/// order, or null when that is not known. `frame` is the frame address of the
/// caller; what lies below it is not looked at. Waits for other threads to be
/// gone.
pub fn collect(frame: usize) ?[]const usize {
    if (!readable(frame) or !alone(wait_ns)) return null;
    return take(frame);
}

/// `collect` without the wait, which another thread can cut short by ending
/// the process.
pub const AtOnce = union(enum) {
    known: []const usize,
    never_known,
    /// Other threads are listed. `collect` can tell whether they stay.
    others,
};
pub fn atOnce(frame: usize) AtOnce {
    if (!readable(frame)) return .never_known;
    if (!os.alone()) return .others;
    return if (take(frame)) |found| .{ .known = found } else .never_known;
}

fn readable(frame: usize) bool {
    if (lost_threads or text[1] == 0 or frame < stack[0] or frame >= stack[1]) return false;
    // A handler on a stack of its own, even one inside the thread's: what it
    // interrupted can be below.
    var alternate: std.c.stack_t = undefined;
    return sigaltstack(null, &alternate) == 0 and alternate.flags & SS_ONSTACK == 0;
}

fn take(frame: usize) ?[]const usize {
    @memset(&slots, 0);
    len = 0;
    return if (scan(frame, stack[1])) list[0..len] else null;
}

/// Takes what is in `from` up to `to`. False when some of it cannot be read, or
/// there are more addresses than `list` holds.
fn scan(from: usize, to: usize) bool {
    var reader = os.Reader.open() orelse return false;
    defer reader.close();
    const page = 4096;
    var words: [page / @sizeOf(usize)]usize = undefined;
    var at = std.mem.alignForward(usize, from, @sizeOf(usize));
    while (at < to) {
        // Up to the end of a page, which is all readable or not at all.
        const n = @min(to - at, page - at % page) / @sizeOf(usize);
        if (n == 0) break;
        if (!reader.read(at, words[0..n])) return false;
        for (words[0..n]) |word| {
            // A C function can sign the address it returns to, in the upper bits.
            const value = if (builtin.cpu.arch == .aarch64) word & 0x0000_7fff_ffff_ffff else word;
            if (value >= text[0] and value < text[1] and !add(value)) return false;
        }
        at += n * @sizeOf(usize);
    }
    return true;
}

fn add(value: usize) bool {
    var i = ((value *% 0x9E37_79B1) >> 7) & (slots.len - 1);
    while (slots[i] != 0) : (i = (i + 1) & (slots.len - 1)) {
        if (slots[i] == value) return true;
    }
    if (len == list.len) return false;
    slots[i] = value;
    list[len] = value;
    len += 1;
    return true;
}

const SS_ONSTACK = 1;
extern "c" fn sigaltstack(ss: ?*const std.c.stack_t, old: ?*std.c.stack_t) c_int;
extern "c" fn pthread_self() *anyopaque;

const os = switch (builtin.os.tag) {
    .macos => darwin,
    .linux => linux_os,
    else => struct {
        fn alone() bool {
            return false;
        }
        fn stackBounds() ?[2]usize {
            return null;
        }
        const Reader = struct {
            fn open() ?Reader {
                return null;
            }
            fn close(_: *Reader) void {}
            fn read(_: *Reader, _: usize, _: []usize) bool {
                return false;
            }
        };
    },
};

const darwin = struct {
    const port = c_uint;
    extern "c" var mach_task_self_: port;
    extern "c" fn mach_port_deallocate(task: port, name: port) c_int;
    extern "c" fn task_threads(task: port, threads: *[*]port, count: *c_uint) c_int;
    extern "c" fn mach_vm_deallocate(task: port, address: u64, size: u64) c_int;
    extern "c" fn mach_vm_read_overwrite(task: port, address: u64, size: u64, data: u64, out: *u64) c_int;
    extern "c" fn pthread_get_stackaddr_np(thread: *anyopaque) *anyopaque;
    extern "c" fn pthread_get_stacksize_np(thread: *anyopaque) usize;

    fn alone() bool {
        var threads: [*]port = undefined;
        var n: c_uint = 0;
        if (task_threads(mach_task_self_, &threads, &n) != 0) return false;
        for (threads[0..n]) |t| _ = mach_port_deallocate(mach_task_self_, t);
        _ = mach_vm_deallocate(mach_task_self_, @intFromPtr(threads), n * @sizeOf(port));
        return n == 1;
    }

    fn stackBounds() ?[2]usize {
        const high = @intFromPtr(pthread_get_stackaddr_np(pthread_self()));
        return .{ high - pthread_get_stacksize_np(pthread_self()), high };
    }

    const Reader = struct {
        fn open() ?Reader {
            return .{};
        }
        fn close(_: *Reader) void {}
        fn read(_: *Reader, from: usize, into: []usize) bool {
            var got: u64 = 0;
            const size = into.len * @sizeOf(usize);
            return mach_vm_read_overwrite(mach_task_self_, from, size, @intFromPtr(into.ptr), &got) == 0 and got == size;
        }
    };
};

const linux_os = struct {
    const linux = std.os.linux;

    /// The links of /proc/self/task are two and one for each thread.
    fn alone() bool {
        var info: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, "/proc/self/task", 0, .{ .NLINK = true }, &info);
        return linux.errno(rc) == .SUCCESS and info.mask.NLINK and info.nlink == 3;
    }

    extern "c" fn pthread_getattr_np(thread: *anyopaque, attr: *anyopaque) c_int;
    extern "c" fn pthread_attr_getstack(attr: *const anyopaque, addr: *usize, size: *usize) c_int;
    extern "c" fn pthread_attr_destroy(attr: *anyopaque) c_int;

    /// Not async-signal-safe: to call at startup. The lower bound comes from
    /// the limit, as musl gives only what of the main stack is mapped so far.
    fn stackBounds() ?[2]usize {
        var attr: [32]u64 = undefined; // larger than any pthread_attr_t
        if (pthread_getattr_np(pthread_self(), &attr) != 0) return null;
        defer _ = pthread_attr_destroy(&attr);
        var addr: usize = 0;
        var size: usize = 0;
        if (pthread_attr_getstack(&attr, &addr, &size) != 0) return null;
        const limit = std.posix.getrlimit(.STACK) catch return null;
        const high = addr + size;
        const most: usize = @intCast(@min(limit.cur, 1 << 30));
        return .{ @min(addr, high -| most), high };
    }

    /// Reads through a pipe: `write` fails on memory that is not mapped.
    const Reader = struct {
        fds: [2]i32,

        fn open() ?Reader {
            var fds: [2]i32 = undefined;
            const rc = linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true });
            return if (linux.errno(rc) == .SUCCESS) .{ .fds = fds } else null;
        }
        fn close(r: *Reader) void {
            _ = linux.close(r.fds[0]);
            _ = linux.close(r.fds[1]);
        }
        /// At most a page, which an empty pipe always takes whole.
        fn read(r: *Reader, from: usize, into: []usize) bool {
            const size = into.len * @sizeOf(usize);
            if (linux.write(r.fds[1], @ptrFromInt(from), size) != size) return false;
            return linux.read(r.fds[0], std.mem.sliceAsBytes(into).ptr, size) == size;
        }
    };
};

test "collect takes what is on the stack, and nothing from another one" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    // Under qemu-user the emulator has threads of its own.
    if (!os.alone()) return error.SkipZigTest;
    prepare(&.{0x1000});
    defer text = .{ 0, 0 };
    var held: [2]usize = .{ 0x1234, 0x0800 };
    std.mem.doNotOptimizeAway(&held);
    const found = collect(@intFromPtr(&held)) orelse return error.NotKnown;
    try std.testing.expect(std.mem.indexOfScalar(usize, found, 0x1234) != null);
    try std.testing.expect(std.mem.indexOfScalar(usize, found, 0x0800) == null);
    // A C function can sign the address it returns to, in the upper bits.
    if (builtin.cpu.arch == .aarch64) {
        var signed: usize = 0x002a_0000_0000_2000;
        std.mem.doNotOptimizeAway(&signed);
        const more = collect(@intFromPtr(&signed)) orelse return error.NotKnown;
        try std.testing.expect(std.mem.indexOfScalar(usize, more, 0x2000) != null);
    }
    // More addresses than there is room for.
    var many: [list.len + 1]usize = undefined;
    for (&many, 0..) |*word, i| word.* = 0x1000 + i;
    std.mem.doNotOptimizeAway(&many);
    try std.testing.expectEqual(null, collect(@intFromPtr(&many)));
    // Outside the stack.
    try std.testing.expectEqual(null, collect(@intFromPtr(&slots)));

    lost_threads = true;
    defer lost_threads = false;
    try std.testing.expectEqual(null, collect(@intFromPtr(&held)));
}

test "collect knows right after a thread is joined" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    if (!os.alone()) return error.SkipZigTest; // an emulator with threads of its own
    prepare(&.{0x1000});
    defer text = .{ 0, 0 };
    for (0..50) |_| {
        const thread = try std.Thread.spawn(.{}, struct {
            fn run() void {}
        }.run, .{});
        thread.join();
        try std.testing.expect(collect(@frameAddress()) != null);
    }
}

test "collect does not know with a second thread alive" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    prepare(&.{0x1000});
    defer text = .{ 0, 0 };
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn wait(d: *std.atomic.Value(bool)) void {
            while (!d.load(.acquire)) std.Thread.yield() catch {};
        }
    }.wait, .{&done});
    defer thread.join();
    defer done.store(true, .release);
    // Without a wait there is only that it is listed.
    const asked = now().?;
    try std.testing.expect(atOnce(@frameAddress()) == .others);
    try std.testing.expect(now().? - asked < wait_ns);
    // A fork does not wait as long as the end of the process does.
    const forks = now().?;
    for (0..20) |_| beforeFork();
    try std.testing.expect(now().? - forks >= 20 * fork_wait_ns);
    try std.testing.expect(now().? - forks < 10 * wait_ns);
    others_at_fork = false;
    // The thread stays, so this waits and then gives up.
    const start = now().?;
    try std.testing.expectEqual(null, collect(@frameAddress()));
    const took = now().? - start;
    try std.testing.expect(took >= wait_ns);
    // Far above `wait_ns`, for a loaded machine.
    try std.testing.expect(took < 100 * wait_ns);
}

test "a read of memory that is not there fails and does not fault" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const page = std.heap.pageSize();
    const map = try std.posix.mmap(null, 2 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    const start = @intFromPtr(map.ptr);
    std.posix.munmap(@alignCast(map[page..]));
    defer std.posix.munmap(@alignCast(map[0..page]));
    try std.testing.expect(scan(start + page - 64, start + page));
    try std.testing.expect(!scan(start + page - 64, start + page + 64));
}

test "a child forked from a process with threads does not know" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    prepare(&.{0x1000});
    defer text = .{ 0, 0 };
    defer lost_threads = false;
    defer others_at_fork = false;
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn wait(d: *std.atomic.Value(bool)) void {
            while (!d.load(.acquire)) std.Thread.yield() catch {};
        }
    }.wait, .{&done});
    beforeFork();
    done.store(true, .release);
    thread.join();
    inChild();
    try std.testing.expectEqual(null, collect(@frameAddress()));
}

var from_handler: ?bool = null;

fn onAlternate(_: std.posix.SIG) callconv(.c) void {
    from_handler = collect(@frameAddress()) != null;
}

test "collect does not know on a signal stack, even one inside the thread's" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    prepare(&.{0x1000});
    defer text = .{ 0, 0 };
    var memory: [1 << 17]u8 align(16) = undefined;
    var old_stack: std.c.stack_t = undefined;
    var new_stack: std.c.stack_t = undefined;
    new_stack.sp = &memory;
    new_stack.size = memory.len;
    new_stack.flags = 0;
    try std.testing.expectEqual(0, sigaltstack(&new_stack, &old_stack));
    defer _ = sigaltstack(&old_stack, null);
    var old_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.USR2, &.{
        .handler = .{ .handler = onAlternate },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.ONSTACK,
    }, &old_action);
    defer std.posix.sigaction(.USR2, &old_action, null);
    try std.posix.raise(.USR2);
    try std.testing.expectEqual(false, from_handler);
}
