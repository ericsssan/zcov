const std = @import("std");

var sink: u32 = 0;
var zero_value: u32 = 0;
const zero: *volatile u32 = &zero_value;

noinline fn act(n: u32) void {
    @as(*volatile u32, &sink).* +%= n;
}

noinline fn die() void {
    if (zero.* == 0) std.process.exit(0); //@Y
}

// Kept this small so that it is inlined. It ends the process, which the plain
// runner of this binary allows.
test "only" {
    act(1); //@Y
    die(); //@Y
    act(2); //@N
}
