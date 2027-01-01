// Bodies of an `if` whose condition shares its line with another branch, or has
// branches of its own. Marked as cases.zig is. The labels come from running the
// same code with a note on each marked line. Each shape has a function whose
// body runs and, where the name ends in `Never`, one whose body does not.

const std = @import("std");

const enabled = true;

noinline fn work(r: *u64, v: u64) void {
    r.* +%= v;
}

noinline fn flush(v: u32) error{Full}!void {
    std.mem.doNotOptimizeAway(v);
    if (v != 0) return error.Full;
}

noinline fn ask(v: bool) bool {
    std.mem.doNotOptimizeAway(v);
    return v;
}

inline fn both(b: bool) bool {
    if (b) return ask(b);
    return false;
}

// zig fmt: off
pub noinline fn payloadCatch(f: ?u32, r: *u64) void {
    if (f) |v| flush(v) catch {
        std.mem.doNotOptimizeAway(v);
        r.* += 2; //@H
    };
}

pub noinline fn payloadCatchNever(f: ?u32, r: *u64) void {
    if (f) |v| flush(v) catch {
        std.mem.doNotOptimizeAway(v);
        r.* += 2; //@M
    };
}

pub noinline fn valueCatch(c: bool, o: error{Full}!void, r: *u64) void {
    if (c) o catch {
        std.mem.doNotOptimizeAway(c);
        r.* += 2; //@H
    };
}

pub noinline fn valueCatchNever(c: bool, o: error{Full}!void, r: *u64) void {
    if (c) o catch {
        std.mem.doNotOptimizeAway(c);
        r.* += 2; //@M
    };
}

pub noinline fn innerElse(c: bool, d: *const bool, r: *u64) void {
    if (c) if (d.*) {} else {
        std.mem.doNotOptimizeAway(d);
        r.* += 2; //@H
    };
}

pub noinline fn innerElseNever(c: bool, d: *const bool, r: *u64) void {
    if (c) if (d.*) {} else {
        std.mem.doNotOptimizeAway(d);
        r.* += 2; //@M
    };
}

pub noinline fn innerFirst(c: bool, d: *const bool, r: *u64) void {
    if (c) { if (d.*) work(r, 1);
        std.mem.doNotOptimizeAway(d);
        r.* += 2; //@H
    }
}

pub noinline fn elseFor(c: bool, xs: *const [2]u32, r: *u64) void {
    if (c) work(r, 1) else for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        r.* += x; //@H
    }
}

pub noinline fn elseForNever(c: bool, xs: *const [2]u32, r: *u64) void {
    if (c) work(r, 1) else for (xs) |x| {
        std.mem.doNotOptimizeAway(x);
        r.* += x; //@M
    }
}

pub noinline fn elseWhile(c: bool, xs: *const [2]u32, r: *u64) void {
    var i: usize = 0;
    if (c) work(r, 1) else while (i < xs.len) : (i += 1) {
        std.mem.doNotOptimizeAway(i);
        r.* += xs[i]; //@H
    }
}

pub noinline fn elseWhileNever(c: bool, xs: *const [2]u32, r: *u64) void {
    var i: usize = 0;
    if (c) work(r, 1) else while (i < xs.len) : (i += 1) {
        std.mem.doNotOptimizeAway(i);
        r.* += xs[i]; //@M
    }
}

pub noinline fn argumentCatch(c: bool, o: *const error{Full}!u32, r: *u64) void {
    if (c) work(r, o.* catch blk: {
        std.mem.doNotOptimizeAway(o);
        break :blk r.* *% 3; //@H
    });
}

pub noinline fn argumentCatchNever(c: bool, o: *const error{Full}!u32, r: *u64) void {
    if (c) work(r, o.* catch blk: {
        std.mem.doNotOptimizeAway(o);
        break :blk r.* *% 3; //@M
    });
}

pub noinline fn argumentOrelse(c: bool, o: *const ?u32, r: *u64) void {
    if (c) work(r, o.* orelse blk: {
        std.mem.doNotOptimizeAway(o);
        break :blk r.* *% 3; //@H
    });
}

pub noinline fn argumentOrelseNever(c: bool, o: *const ?u32, r: *u64) void {
    if (c) work(r, o.* orelse blk: {
        std.mem.doNotOptimizeAway(o);
        break :blk r.* *% 3; //@M
    });
}

pub noinline fn argumentIf(c: bool, d: *const bool, r: *u64) void {
    if (c) work(r, if (d.*) blk: {
        std.mem.doNotOptimizeAway(d);
        break :blk r.* *% 3; //@H
    } else 2);
}

pub noinline fn argumentIfNever(c: bool, d: *const bool, r: *u64) void {
    if (c) work(r, if (d.*) blk: {
        std.mem.doNotOptimizeAway(d);
        break :blk r.* *% 3; //@M
    } else 2);
}

pub noinline fn comptimeGuard(a: u32, r: *u64) void {
    if (a == 0) return; if (enabled) {
        std.mem.doNotOptimizeAway(r);
        r.* += 7; //@H
    }
}

pub noinline fn comptimeGuardNever(a: u32, r: *u64) void {
    if (a == 0) return; if (enabled) {
        std.mem.doNotOptimizeAway(r);
        r.* += 7; //@M
    }
}

pub noinline fn comptimeFor(n: usize, xs: *const [2]u32, r: *u64) void {
    for (xs[0..n]) |x| if (enabled) {
        std.mem.doNotOptimizeAway(x);
        r.* += x; //@H
    };
}

pub noinline fn comptimeForNever(n: usize, xs: *const [2]u32, r: *u64) void {
    for (xs[0..n]) |x| if (enabled) {
        std.mem.doNotOptimizeAway(x);
        r.* += x; //@M
    };
}

pub noinline fn comptimeElse(c: bool, r: *u64) void {
    if (c) work(r, 8) else if (enabled) {
        std.mem.doNotOptimizeAway(r);
        r.* += 7; //@H
    }
}

pub noinline fn comptimeElseNever(c: bool, r: *u64) void {
    if (c) work(r, 8) else if (enabled) {
        std.mem.doNotOptimizeAway(r);
        r.* += 7; //@M
    }
}

pub noinline fn negated(a: bool, b: *const bool, r: *u64) void {
    if (!(a or b.*)) {
        r.* +%= 3; //@H
    } else {
        r.* +%= 6; //@M
    }
}

pub noinline fn negatedNever(a: bool, b: *const bool, r: *u64) void {
    if (!(a or b.*)) {
        r.* +%= 3; //@M
    } else {
        r.* +%= 6; //@H
    }
}

pub noinline fn ifInside(a: bool, b: *const bool, r: *u64) void {
    if (if (b.*) a else r.* > 9) {
        r.* +%= 3; //@H
    } else {
        r.* +%= 6; //@M
    }
}

pub noinline fn ifInsideNever(a: bool, b: *const bool, r: *u64) void {
    if (if (b.*) a else r.* > 9) {
        r.* +%= 3; //@M
    } else {
        r.* +%= 6; //@H
    }
}

pub noinline fn inlineOperand(a: bool, b: bool, r: *u64) void {
    if (a and both(b)) {
        work(r, 3); //@H
    } else if (a) {
        work(r, 4); //@M
    }
}

pub noinline fn inlineOperandNever(a: bool, b: bool, r: *u64) void {
    if (a and both(b)) {
        work(r, 3); //@M
    } else if (a) {
        work(r, 4); //@H
    }
}
// zig fmt: on
