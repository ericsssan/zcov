const g = @import("g.zig");
const x = @import("sub/x.zig");

test "a" {
    var n: u32 = 1;
    _ = &n;
    _ = g.val(1, n);
    _ = g.pick(u32, n);
    _ = x.foo();
}
