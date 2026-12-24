//! Generic functions. Zig 0.17's line table starts some of these on a line from
//! somewhere else. The integration test pins the line numbers below.

pub fn max(comptime T: type, a: T, b: T) T {
    if (a > b) {
        return a;
    }
    return b;
}

pub noinline fn unused(x: u32) u32 {
    return x *% 3;
}

pub fn same(comptime T: type, x: T) !T {
    return x;
}

pub fn spread(
    comptime T: type,
    x: T,
) T {
    return x +% 1;
}
