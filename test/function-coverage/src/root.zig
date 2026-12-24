const std = @import("std");
const pair = @import("pair.zig");
const advanced = @import("advanced.zig");
const generic = @import("generic.zig");
const unmeasured = @import("unmeasured");

test "call one of the two emitted functions" {
    try std.testing.expectEqual(@as(u32, 5), pair.called(4));
}

test "separate same names and instantiations, and inline a helper" {
    try std.testing.expectEqual(@as(u32, 5), advanced.A.same(4));
    try std.testing.expectEqual(@as(u32, 7), advanced.generic(@as(u32, 4)));
    try std.testing.expectEqual(@as(u32, 8), advanced.callInline(4));
    try std.testing.expectEqual(@as(u32, 9), unmeasured.withoutCounter(4));
}

test "generic functions, one of them unused" {
    try std.testing.expectEqual(@as(u32, 2), generic.max(u32, 1, 2));
    try std.testing.expectEqual(@as(i64, 3), generic.max(i64, 3, 2));
    try std.testing.expectEqual(@as(u32, 5), try generic.same(u32, 5));
    try std.testing.expectEqual(@as(u8, 6), generic.spread(u8, 5));
    var x: u32 = 0;
    _ = &x;
    if (x != 0) _ = generic.unused(x);
}
