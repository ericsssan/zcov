// What follows a body in braces carries the line of the body's last statement,
// or of a loop's `else` value, and runs when that line did not. Marked as
// cases.zig is. Each function comes twice: one skips the line in question, the
// other runs it. Two loop heads have no mark, as an optimised build reports them
// missed.
const std = @import("std");
const cases = @import("cases.zig");

var sink: u64 = 0;

noinline fn act(v: u64) void {
    std.mem.doNotOptimizeAway(v);
}

noinline fn get(fail: bool, v: u64) error{Full}!u64 {
    return if (fail) error.Full else v;
}

noinline fn find(none: bool, v: u64) ?u64 {
    return if (none) null else v;
}

pub noinline fn loopElseNever(items: []const u32, want: u32) u32 {
    const at: u32 = for (items, 0..) |x, i| { //@H
        if (x == want) break @intCast(i); //@H
    } else 99; //@M
    return at; //@H
}

pub noinline fn loopElseRun(items: []const u32, want: u32) u32 {
    const at: u32 = for (items, 0..) |x, i| { //@H
        if (x == want) break @intCast(i); //@H
    } else 99; //@H
    return at; //@H
}

pub noinline fn loopElseCallNever(x: u64) u64 {
    const v = outer: for (0..3) |i| {
        for (0..2) |j| {
            if (i + j == x) break :outer i; //@H
        }
    } else find(false, 7).?; //@M
    return v; //@H
}

pub noinline fn loopElseCallRun(x: u64) u64 {
    const v = outer: for (0..3) |i| { //@H
        for (0..2) |j| { //@H
            if (i + j == x) break :outer i; //@H
        }
    } else find(false, 7).?; //@H
    return v; //@H
}

pub noinline fn lastBreakNever(x: u64) u64 {
    const v: u64 = blk: { //@U
        if (x == 0) break :blk 3; //@H
        if (x == 1) { //@M
            act(1); //@M
            break :blk 4; //@M
        }
        act(2); //@M
        break :blk 5; //@M
    };
    return v; //@H
}

pub noinline fn lastBreakRun(x: u64) u64 {
    const v: u64 = blk: { //@U
        if (x == 0) break :blk 3; //@H
        if (x == 1) { //@H
            act(1); //@M
            break :blk 4; //@M
        }
        act(2); //@H
        break :blk 5; //@H
    };
    return v; //@H
}

pub noinline fn deferIfNever(verbose: bool) void {
    defer if (verbose) { //@H
        act(1); //@M
        act(2); //@M
    };
    act(3); //@H
}

pub noinline fn deferIfRun(verbose: bool) void {
    defer if (verbose) { //@H
        act(1); //@H
        act(2); //@H
    };
    act(3); //@H
}

pub noinline fn elseInlinedNever(x: u64, r: *u64) void {
    if (x < 2) { //@H
        if (x == 0) { //@H
            act(1); //@H
        } else {
            cases.mix(r, 20); //@M
            cases.mix(r, 21); //@M
        }
    } else {
        if (x == 2) { //@M
            act(3); //@M
        } else {
            act(4); //@M
        }
    }
}

pub noinline fn elseInlinedRun(x: u64, r: *u64) void {
    if (x < 2) { //@H
        if (x == 0) { //@H
            act(1); //@M
        } else {
            cases.mix(r, 20); //@U
            cases.mix(r, 21); //@H
        }
    } else {
        if (x == 2) { //@M
            act(3); //@M
        } else {
            act(4); //@M
        }
    }
}

pub noinline fn lastReturnNever(items: []const u64, none: bool) void {
    for (items) |x| { //@H
        if (items.len > 1) { //@H
            if (x == 1) { //@H
                sink +%= find(none, x) orelse return; //@H
                return; //@M
            }
        }
    }
    act(3); //@M
}

pub noinline fn lastReturnRun(items: []const u64, none: bool) void {
    for (items) |x| { //@H
        if (items.len > 1) { //@H
            if (x == 1) { //@H
                sink +%= find(none, x) orelse return; //@H
                return; //@H
            }
        }
    }
    act(3); //@M
}

pub noinline fn lastOrelseNever(items: []const u64, none: bool) void {
    for (items) |x| { //@H
        act(x); //@H
    } else {
        sink +%= find(none, 1) orelse return; //@H
        sink +%= find(!none, 2) orelse return; //@M
    }
    act(3); //@M
}

pub noinline fn lastOrelseRun(items: []const u64, none: bool) void {
    for (items) |x| { //@H
        act(x); //@H
    } else {
        sink +%= find(none, 1) orelse return; //@H
        sink +%= find(!none, 2) orelse return; //@H
    }
    act(3); //@M
}

pub noinline fn lastCatchNever(items: []const u64, none: bool) void {
    var s: u64 = 3;
    for (items) |x| { //@H
        act(x); //@H
    } else {
        s = find(none, 1) orelse return; //@H
        s = get(!none, 2) catch 1; //@M
    }
    act(s); //@M
}

pub noinline fn lastCatchRun(items: []const u64, none: bool) void {
    var s: u64 = 3;
    for (items) |x| { //@H
        act(x); //@H
    } else {
        s = find(none, 1) orelse return; //@H
        s = get(!none, 2) catch 1; //@H
    }
    act(s); //@H
}

pub noinline fn elseIfReturnNever(a: bool, b: bool, c: bool, r: *u64) void {
    defer act(9); //@H
    if (a) { //@H
        r.* +%= 7; //@H
    } else if (b) { //@M
        act(2); //@M
    } else if (c) return; //@M
    act(3); //@H
}

pub noinline fn elseIfReturnRun(a: bool, b: bool, c: bool, r: *u64) void {
    defer act(9); //@H
    if (a) { //@H
        r.* +%= 7; //@M
    } else if (b) { //@H
        act(2); //@M
    } else if (c) return; //@H
    act(3); //@M
}

pub noinline fn switchInLoopNever(x: u32) void {
    for (0..2) |i| { //@H
        switch (x) { //@H
            0 => continue, //@M
            1 => break, //@U
            2 => {
                act(42); //@M
                act(43); //@M
            },
            else => act(i), //@M
        }
        act(1); //@M
    }
    act(2); //@H
}

pub noinline fn switchInLoopRun(x: u32) void {
    for (0..2) |i| { //@H
        switch (x) { //@H
            0 => continue, //@M
            1 => break, //@M
            2 => {
                act(42); //@M
                act(43); //@M
            },
            else => act(i), //@U
        }
        act(1); //@U
    }
    act(2); //@H
}
