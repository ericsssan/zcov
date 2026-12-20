const std = @import("std");
const pair = @import("pair.zig");
const advanced = @import("advanced.zig");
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
