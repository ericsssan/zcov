const g = @import("g.zig");
const local = @import("local.zig");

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
    // Compiled here and never run.
    if (n == 0) {
        _ = local.Wrap(u64).run(n);
        _ = local.Wrap(u64).plain(n);
        _ = local.pass(n);
    }
}
