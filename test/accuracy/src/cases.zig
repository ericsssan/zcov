// Accuracy cases. Every line marked //@H ran and must be reported hit; every
// line marked //@M never ran and must not be. A line marked //@U ran and may
// be left out as not settled, but must not be reported missed. A line marked
// //@X never ran and must be reported missed. Unmarked lines are not judged.
// The tests in root.zig decide what runs; keep the two files in step.

const std = @import("std");

fn mayFail(x: i32) !i32 {
    if (x < 0) return error.Negative; //@H
    return x + 1; //@H
}

// The success path after a `try` has no counter of its own and is laid out
// after the error stub, which does: address order pins it to the stub.
pub fn tryNoErr(x: i32) !i32 {
    const a = try mayFail(x); //@H
    const b = try mayFail(a); //@H
    const c = a + b; //@H
    return c; //@H
}

// The first `try` fails: nothing after it runs.
pub fn tryErr(x: i32) !i32 {
    const a = try mayFail(x); //@H
    const b = try mayFail(a); //@M
    return a + b; //@M
}

pub var counter: i32 = 0;

// Success path: the errdefers never run.
pub fn deferOk(fail: bool) !void {
    defer counter += 1; //@H
    errdefer counter += 100; //@M
    errdefer {
        counter += 1000; //@M
    }
    if (fail) return error.Boom; //@H
    counter += 2; //@H
}

// Error path: the errdefers run, the code after the early return does not.
pub fn deferErr(fail: bool) !void {
    defer counter += 1; //@H
    errdefer counter += 100; //@H
    errdefer {
        counter += 1000; //@H
    }
    if (fail) return error.Boom; //@H
    counter += 2; //@M
}

pub fn early(x: i32) i32 {
    if (x > 0) { //@H
        return 1; //@H
    }
    const y = x * 2; //@M
    return y; //@M
}

pub fn ifElse(x: i32) i32 {
    var r: i32 = 0; //@H
    if (x > 0) { //@H
        r = x * 2; //@H
        r += 1; //@H
    } else {
        r = -x; //@M
        r -= 1; //@M
    }
    return r; //@H
}

pub fn braceless(x: i32) i32 {
    var r: i32 = x; //@H
    if (x == 12345) //@H
        r = 99; //@M
    return r; //@H
}

pub fn ifExpr(x: i32) i32 {
    const v = if (x > 1000) //@H
        x * 3 //@M
    else
        x * 4; //@H
    return v; //@H
}

pub fn loopN(n: usize) usize {
    var total: usize = 0; //@H
    for (0..n) |j| { //@H
        total += j * 2; //@H
    }
    return total; //@H
}

pub fn catchBlock(x: i32) i32 {
    const v = mayFail(x) catch { //@H
        counter += 7; //@M
        return -1; //@M
    };
    return v; //@H
}

pub fn labeled(n: u32) u32 {
    var i: u32 = 0; //@H
    outer: while (i < n) : (i += 1) { //@H
        if (i == 3) break :outer; //@H
    }
    return i; //@H
}

pub fn safeIndex(xs: []const u8, i: usize) u8 {
    if (i >= xs.len) { //@H
        @panic("out of range"); //@M
    }
    return xs[i]; //@H
}

pub var sink: u32 = 0;

// Switch prongs have no counter of their own. When a prong's first statement
// has one (the early-return guard below, or a `try`'s error stub) and it never
// fired, that counter must not be taken as the prong's entry.
pub fn prongGuard(op: u8, len: usize) i32 {
    switch (op) {
        0x70...0x7F => {
            if (len < 2) return -1; //@H
            sink +%= op; //@H
            return 1; //@H
        },
        else => return 0,
    }
}

pub fn prongTry(op: u8, x: i32) !i32 {
    switch (op) {
        0x70...0x7F => {
            const a = try mayFail(x); //@H
            sink +%= op; //@H
            // The return all prongs share carries this line.
            return a; //@U
        },
        // A panic path is presumed not taken, so the prong above is the one
        // that ran.
        else => unreachable,
    }
}

// The same guard, taken: the guard line ran, the rest of the prong did not.
pub fn prongGuardTaken(op: u8, len: usize) i32 {
    switch (op) {
        0x70...0x7F => {
            if (len < 2) return -1; //@H
            sink +%= op; //@M
            return 1; //@M
        },
        else => return 0,
    }
}

// A deferred statement first: its copy on the early-exit path has a counter
// that never fired, which is not the prong's entry either.
pub fn prongDefer(op: u8, len: usize) i32 {
    switch (op) {
        0x70...0x7F => {
            defer sink +%= 1; //@U
            if (len < 2) return -1; //@H
            sink +%= op; //@H
            return 1; //@H
        },
        else => return 0,
    }
}

pub fn prongErrdefer(op: u8, x: i32) !i32 {
    switch (op) {
        0x70...0x7F => {
            errdefer sink +%= 2; //@M
            const a = try mayFail(x); //@H
            sink +%= op; //@H
            return a; //@U
        },
        else => unreachable,
    }
}

// Optimised builds inline these, and can leave the calling line without any
// code of its own that runs. Lines that never ran must not gain a hit from
// code the optimiser moved out of their branch.
pub var inline_sum: u64 = 0;

noinline fn opaqueCall(x: u64) u64 {
    std.mem.doNotOptimizeAway(x);
    return x +% 1;
}

inline fn wraps(x: u64) u64 {
    return opaqueCall(x) +% 2;
}

inline fn isBig(x: u64) bool {
    return x *% 3 > 100;
}

pub fn deferredInline(items: []const u8) !usize {
    var list: std.ArrayList(u8) = .empty; //@H
    defer list.deinit(std.testing.allocator); //@H
    try list.appendSlice(std.testing.allocator, items); //@H
    return list.items.len; //@H
}

pub fn neverInlined(take: bool, x: u64) u64 {
    var r = x;
    if (take) {
        r = wraps(x); //@M
    }
    return r; //@H
}

pub fn neverIteratedInline(xs: []const u64) void {
    for (xs) |x| {
        inline_sum +%= wraps(x); //@M
    }
}

pub fn shortCircuitInline(take: bool, x: u64) bool {
    return take and //@H
        isBig(x); //@M
}

pub fn oneArmInline(take: bool, x: u64) u64 {
    var r: u64 = 0;
    if (take) {
        r = wraps(x); //@M
    } else {
        r = wraps(x); //@H
    }
    // Not judged: an x86-64 ReleaseSafe build reports it missed (#70).
    return r;
}

// Optimised builds can leave the bodies below no code of their own, only a
// value that differs by the path taken, and give their lines to the path
// around them. Each is written twice: once for a body that runs and once for
// one that never does. Not inlined, so that each keeps its shape.
pub noinline fn selectNever(take: bool, a: u64, b: u64) u64 {
    var r = a;
    if (take)
        r = b; //@M
    return r;
}

pub noinline fn selectRun(take: bool, a: u64, b: u64) u64 {
    var r = a;
    if (take)
        r = b; //@U
    return r;
}

pub noinline fn selectLoopNever(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1)
            r = b; //@M
    }
    return r;
}

pub noinline fn selectLoopRun(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1)
            r = b; //@U
    }
    return r;
}

pub noinline fn selectBracedNever(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            r = x; //@M
        }
    }
    return r;
}

pub noinline fn selectBracedRun(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            r = x; //@U
        }
    }
    return r;
}

pub noinline fn selectBothNever(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    var s = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            r, s = .{ x, x }; //@M
        }
    }
    std.mem.doNotOptimizeAway(s);
    return r;
}

pub noinline fn selectBothRun(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    var s = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            r, s = .{ x, x }; //@U
        }
    }
    std.mem.doNotOptimizeAway(s);
    return r;
}

pub noinline fn selectNestedNever(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            {
                r = x; //@M
            }
        }
    }
    return r;
}

pub noinline fn selectNestedRun(xs: *const [2]?u32, bits: u32, a: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            {
                r = x; //@U
            }
        }
    }
    return r;
}

// The constant of the call after the body has no line of its own.
pub noinline fn selectCallNever(xs: *const [2]?u32, bits: u32, a: ?u32, b: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            std.mem.doNotOptimizeAway(@as(u64, 1));
            r = b; //@M
        }
        std.mem.doNotOptimizeAway(@as(u64, 2));
    }
    return r;
}

pub noinline fn selectCallRun(xs: *const [2]?u32, bits: u32, a: ?u32, b: ?u32) ?u32 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            std.mem.doNotOptimizeAway(@as(u64, 1));
            r = b; //@U
        }
        std.mem.doNotOptimizeAway(@as(u64, 2));
    }
    return r;
}

// The second condition is merged into the first, so the code that carries the
// second body's line is on the path where that body does not run.
pub noinline fn selectOpposite(take: bool, a: ?u32, b: ?u32, out: *?u32) ?u32 {
    var r = a;
    var s = b;
    if (take)
        r = b; //@M
    if (!take)
        s = a; //@U
    out.* = s;
    return r;
}
