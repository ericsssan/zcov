const std = @import("std");
const lib = @import("lib");

test "larger" {
    var a: u32 = 3;
    var b: u32 = 5;
    std.mem.doNotOptimizeAway(.{ &a, &b });
    try std.testing.expectEqual(@as(u32, 5), lib.larger(&a, &b));
}
