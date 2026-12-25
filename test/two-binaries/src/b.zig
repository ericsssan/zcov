const g = @import("g.zig");

fn other(comptime T: type) T {
    return 0;
}

test "b" {
    var n: u32 = 1;
    _ = &n;
    if (n == 0) _ = g.val(2, n);
    // Takes a number, so `pick`'s differs between the two binaries.
    _ = other(u16);
    _ = g.pick(u32, n);
}
