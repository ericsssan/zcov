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
