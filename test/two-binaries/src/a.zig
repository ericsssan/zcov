const g = @import("g.zig");
const x = @import("sub/x.zig");
const local = @import("local.zig");

pub const second = {};

test "a" {
    var n: u32 = 1;
    _ = &n;
    _ = g.val(1, n);
    _ = g.pick(u32, n);
    _ = x.foo();
    _ = local.Wrap(u32).run(n);
    _ = local.Wrap(u32).plain(n);
    _ = local.pass(n);
}
