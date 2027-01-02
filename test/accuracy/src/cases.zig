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
        r = b; //@H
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
            r = b; //@H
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
            r = x; //@H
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
            r, s = .{ x, x }; //@H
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
                r = x; //@H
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
            r = b; //@H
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
        s = a; //@H
    out.* = s;
    return r;
}

// A store can move to where the paths join, whatever its place in the body.
pub noinline fn storesNever(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    var s = b;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            s = 0; //@M
            r = 0; //@M
        }
    }
    std.mem.doNotOptimizeAway(&s);
    return r;
}

pub noinline fn storesRun(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    var s = b;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            s = 0; //@H
            r = 0; //@H
        }
    }
    std.mem.doNotOptimizeAway(&s);
    return r;
}

pub noinline fn deferNever(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            defer r = b; //@M
        }
    }
    return r;
}

pub noinline fn deferRun(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            defer r = b; //@H
        }
    }
    return r;
}

pub noinline fn loopBodyNever(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            for (0..1) |_| {
                r = b; //@M
            }
        }
    }
    return r;
}

pub noinline fn loopBodyRun(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            for (0..1) |_| {
                r = b; //@H
            }
        }
    }
    return r;
}

pub noinline fn breakValueNever(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        r = if (bits & 1 == 1) blk: {
            break :blk b; //@M
        } else r;
    }
    return r;
}

pub noinline fn breakValueRun(xs: *const [2]u64, bits: u32, a: u64, b: u64) u64 {
    var r = a;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        r = if (bits & 1 == 1) blk: {
            break :blk b; //@H
        } else r;
    }
    return r;
}

// The body starts but does not get to the assignment. The compiler makes a
// copy of the loop for each value of `leave`, and only one of them runs.
pub noinline fn returnBefore(xs: *const [2]u64, bits: *const u32, leave: bool, b: u64, out: *u64) u64 {
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits.* > 100) {
            if (bits.* & 7 == 1 and leave) return b; //@H
            out.* = b; //@M
        }
    }
    return 0;
}

pub noinline fn returnBeforeNot(xs: *const [2]u64, bits: *const u32, leave: bool, b: u64, out: *u64) u64 {
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits.* > 100) {
            if (bits.* & 7 == 1 and leave) return b; //@H
            out.* = b; //@H
        }
    }
    return 0;
}

pub noinline fn switchBefore(xs: *const [2]u64, bits: *const u32, leave: bool, k: u64, out: *u64) u64 {
    var n = k;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits.* > 100) {
            const q: u64 = switch (n & 3) {
                0 => 7,
                1 => if (leave) return k else 9,
                else => n *% 3,
            };
            n +%= q; //@M
            out.* = k; //@M
        }
    }
    return n;
}

pub noinline fn orelseBefore(xs: *const [2]u64, v: *const ?u64, bits: u32, b: u64) u64 {
    var r: u64 = 0;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits & 1 == 1) {
            const n = v.* orelse return b;
            r +%= n; //@M
        }
    }
    return r;
}

pub noinline fn elseRuns(xs: *const [2]u64, take: bool, a: u64, b: u64) u64 {
    var r = b;
    var s = b;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (take) {
            s = a; //@M
        } else {
            r = b *% 3; //@H
        }
    }
    std.mem.doNotOptimizeAway(&s);
    return r;
}

// The first operand leads past the body, and has a lower counter than it.
pub noinline fn negatedOr(xs: *const [2]u64, bits: *const u32, a: u32) u64 {
    var r: u64 = 0;
    for (xs) |x| {
        if (!(bits.* > 100 or a == 5)) {
            r +%= x; //@M
        } else {
            r +%= 1; //@H
        }
    }
    return r;
}

// A condition known at compile time has no code; its body is still judged.
pub noinline fn comptimeCondition(comptime T: type, take: bool, a: T) T {
    var r = a;
    if (T == u64) {
        r +%= 1; //@H
        if (take) {
            r +%= 2; //@M
        }
    }
    return r;
}

inline fn observed(v: u64) u64 {
    std.mem.doNotOptimizeAway(v);
    return v +% 9;
}

pub noinline fn inlineCallAfter(xs: *const [2]u64, bits: *const u32, leave: bool, k: u64) u64 {
    var n = k;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (bits.* > 100) {
            n +%= 1; //@H
            if (bits.* & 7 == 1 and leave) return n; //@H
            n = observed(n); //@M
        }
    }
    return n;
}

pub noinline fn payload(xs: *const [2]u64, v: *const ?u64, b: u64) u64 {
    var r = b;
    for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        if (v.*) |n| {
            r = n; //@M
        } else {
            r +%= 1; //@H
        }
    }
    return r;
}

// Another branch on the line of the condition. Only the nearest one says
// whether the body runs.
pub noinline fn elseIfNever(a: u32, r: *u64) void {
    if (a == 0) r.* += 1 else if (a == 1) {
        r.* += 2; //@M
    } else {
        r.* += 3; //@H
    }
}

pub noinline fn elseIfRun(a: u32, r: *u64) void {
    if (a == 0) r.* += 1 else if (a == 1) {
        r.* += 2; //@H
    } else {
        r.* += 3; //@M
    }
}

pub noinline fn elseIfValueNever(a: u32, r: *u64) void {
    const y: u64 = if (a == 0) 1 else if (a == 1) blk: {
        std.mem.doNotOptimizeAway(r);
        break :blk r.* *% 3; //@M
    } else 4;
    r.* += y;
}

pub noinline fn elseIfValueRun(a: u32, r: *u64) void {
    const y: u64 = if (a == 0) 1 else if (a == 1) blk: {
        std.mem.doNotOptimizeAway(r);
        break :blk r.* *% 3; //@H
    } else 4;
    r.* += y;
}

// zig fmt: off
pub noinline fn returnThenIfNever(a: u32, r: *u64) void {
    if (a == 0) return; if (a == 1) {
        r.* += 2; //@M
    } else {
        r.* += 3; //@H
    }
}

pub noinline fn returnThenIfRun(a: u32, r: *u64) void {
    if (a == 0) return; if (a == 1) {
        r.* += 2; //@H
    } else {
        r.* += 3; //@M
    }
}
// zig fmt: on

pub noinline fn elseIfLoopNever(xs: *const [2]u32, r: *u64) void {
    for (xs) |x| {
        if (x == 1) r.* += 1 else if (x == 0) {
            r.* += 2; //@M
        } else {
            r.* += 3; //@H
        }
    }
}

pub noinline fn elseIfLoopRun(xs: *const [2]u32, r: *u64) void {
    for (xs) |x| {
        if (x == 1) r.* += 1 else if (x == 0) {
            r.* += 2; //@H
        } else {
            r.* += 3; //@M
        }
    }
}

// The loop's own branch is on the line of the condition, and its next step on
// the line that closes the body.
pub noinline fn forIfNever(xs: *const [2]u32, r: *u64) void {
    for (xs) |x| if (x == 7) {
        r.* += 2; //@M
    };
}

pub noinline fn forIfRun(xs: *const [2]u32, r: *u64) void {
    for (xs) |x| if (x == 1) {
        r.* += 2; //@H
    }; //@H
}

// An optimised build can copy the first condition, on each side of the check
// of the stack's depth.
pub noinline fn guardsNever(on: *const bool, r: *u64) void {
    if (on.*) {
        std.mem.doNotOptimizeAway(r); //@M
    }
    if (r.* == 77) {
        r.* = 1; //@M
    }
    if (on.*) {
        r.* += 2; //@M
    }
}

pub noinline fn guardsRun(on: *const bool, r: *u64) void {
    if (on.*) {
        std.mem.doNotOptimizeAway(r); //@H
    }
    if (r.* == 77) {
        r.* = 1; //@M
    }
    if (on.*) {
        r.* += 2; //@H
    }
}

/// Inlined into bodies.zig. From its own file it would not show the error there.
pub inline fn mix(r: *u64, v: u64) void {
    r.* = (r.* ^ v) *% 31;
}
