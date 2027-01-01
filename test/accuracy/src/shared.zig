// Code that runs on several paths carries the line written last, and runs when
// that line did not. Marked as cases.zig is, and judged in a Debug build only:
// an optimised build's line figures are approximate.
pub var sink: u32 = 0;

// The join after a `switch` carries the last line of its `else` prong, and runs
// whichever prong did.
pub fn elseLast(n: u32) void {
    switch (n) { //@H
        0 => sink +%= 1, //@U
        else => {
            sink +%= 2; //@M
            sink +%= 3; //@M
        },
    }
}

pub fn elseValue(n: u32) u32 {
    const v = switch (n) { //@H
        0 => n +% 7,
        else => blk: {
            sink +%= 4; //@M
            break :blk n *% 3; //@M
        },
    };
    return v; //@H
}

pub const Triple = struct { x: u32, y: u32, z: u32 };

// The test of an `and` or `or` as a whole carries the line of its last operand
// but one, and runs when that operand was skipped.
pub fn andSkipped(s: *const Triple) u32 {
    if (s.x > 1 and //@H
        s.y > 2 and //@M
        s.z > 3) //@M
    {
        return 1; //@M
    }
    return 0; //@H
}

pub fn orSkipped(s: *const Triple) bool {
    const r = s.y > 2 or //@H
        s.x > 1 or //@M
        s.z > 3; //@M
    return r; //@H
}

// Every operand ran: none may be reported missed.
pub fn andRun(s: *const Triple) u32 {
    if (s.y > 2 and //@U
        s.z > 3 and //@U
        s.y > 4) //@U
    {
        return 1; //@H
    }
    return 0; //@M
}

pub fn orRun(s: *const Triple) bool {
    const r = s.x > 1 or //@U
        s.x > 2 or //@U
        s.x > 3; //@U
    return r; //@H
}

fn put(x: u32) void {
    sink +%= x;
}

fn some(x: u32) ?u32 {
    return if (x == 0) null else x;
}

fn fallible(x: u32) !u32 {
    return if (x == 0) error.Zero else x;
}

fn twice(x: u32) u32 {
    sink +%= x;
    return x *% 2;
}

// The join after a branch carries the last line of a body without braces.
pub fn braceless(n: u32, list: []const u32) void {
    if (n > 9) //@H
        put(1); //@M
    if (n == 0) //@H
        put(2) //@H
    else
        put(3); //@M
    for (list) |v| //@H
        put(v); //@M
}

pub fn fallbacks(n: u32) void {
    const a = some(n) orelse //@H
        twice(n); //@M
    const b = fallible(n +% 1) catch //@H
        twice(n); //@M
    put(a +% b); //@H
}

const Some = enum(u32) { zero, _ };

pub fn underscore(n: u32) void {
    switch (@as(Some, @fromBackingInt(@intCast(n)))) { //@H
        .zero => put(n), //@U
        _ => {
            put(4); //@M
            put(5); //@M
        },
    }
}

// A braced body whose closing brace shares its last statement's line is shown
// not to have run, and stays missed rather than not settled.
// zig fmt: off
pub fn disproven(n: u32, list: []const u32) void {
    switch (n) { //@H
        0 => put(n), //@U
        else => for (list) |v| { //@X
            put(v); //@X
            put(v +% 1); }, //@X
    }
    switch (n) { //@H
        0 => put(n), //@U
        else => if (n == 1) { //@X
            put(6); } else { //@X
            put(7); }, //@X
    }
}
// zig fmt: on

// A prong other than `else` and `_` can be the one written last. A range is
// tested after the other prongs, so with an empty `else` the join is its.
pub fn rangeAfterEmptyElse(n: u32) void {
    switch (n) { //@H
        0 => put(n), //@U
        else => {},
        5...9 => {
            put(2); //@M
            put(3); //@M
        },
    }
}

const Named = enum(u32) { zero, one, _ };

// So is a `_` prong that names a tag too.
pub fn mixedUnderscore(n: u32) void {
    switch (@as(Named, @fromBackingInt(@intCast(n)))) { //@H
        .zero => put(n), //@U
        _, .one => {
            put(4); //@M
            put(5); //@M
        },
    }
}

// And a prong with one value, the last of its switch.
pub fn namedLast(e: anyerror) void {
    switch (e) { //@H
        error.First => put(1), //@U
        error.Second => {
            put(2); //@M
            put(3); //@M
        },
        else => {},
    }
}

pub fn namedLastValue(e: anyerror) u32 {
    const v = switch (e) { //@H
        error.First => sink, //@U
        error.Second => blk: {
            sink +%= 4; //@M
            break :blk sink *% 3; //@M
        },
        else => 0,
    };
    return v; //@H
}

const Op = enum(u32) { push, add };

// A `continue` branches straight to its prong, which the switch also reaches
// through its jump table. The prong no path takes must not read as run.
pub fn continued(op: Op) void {
    sw: switch (op) { //@H
        .push => {
            put(1); //@U
            if (sink == 0) continue :sw .push;
        },
        .add => {
            put(2); //@M
            put(3); //@M
        },
    }
}

pub fn continuedInt(n: u32) void {
    sw: switch (n) { //@H
        0 => {
            put(1); //@U
            if (sink == 0) continue :sw 0;
        },
        7 => {
            put(2); //@M
            put(3); //@M
        },
        else => return,
    }
}

// The line of a closing brace also holds what follows it, which runs when the
// body before the brace did not.
pub fn elseArms(n: u32) void {
    if (n == 1) { //@H
        put(1); //@M
    } else if (n == 2) { //@H
        put(2); //@M
    } else put(3); //@H
}

// And it does not run when an earlier body did, although the code after the
// whole statement carries the line of the last arm.
pub fn elseArmsSkipped(n: u32) void {
    if (n == 0) { //@H
        put(1); //@H
    } else if (n == 2) { //@M
        put(2); //@M
    } else if (n == 3) put(3); //@M
}

pub fn lastElseSkipped(n: u32) void {
    if (n == 0) { //@H
        put(1); //@H
    } else if (n == 2) { //@M
        put(2); //@M
    } else put(3); //@M
}

// The counter of a skipped operand says nothing about the prong it is in, and
// the prong has no other.
pub fn operandFirst(s: *const Triple, n: u32) bool {
    var ok = false; //@H
    switch (n) { //@H
        0 => {
            ok = s.x == 0 or s.y == 0; //@U
            put(1); //@U
        },
        else => put(2), //@M
    }
    return ok; //@H
}

const Flag = struct {
    on: bool,
    noinline fn get(f: Flag) bool {
        return f.on; //@M
    }
};

// Braces in the skipped operand do not end it.
pub fn operandBraces(s: *const Triple, n: u32) bool {
    var ok = false; //@H
    switch (n) { //@H
        0 => {
            ok = s.x == 0 or (Flag{ .on = s.y == 0 }).get(); //@U
            put(1); //@U
        },
        else => {
            put(2); //@M
        },
    }
    switch (n) { //@H
        0 => {
            // zig fmt: off
            ok = s.x == 0 or blk: { put(3); break :blk Flag.get(.{ .on = s.y == 0 }); }; //@U
            // zig fmt: on
            put(4); //@U
        },
        else => {
            put(5); //@M
        },
    }
    return ok; //@H
}
