const std = @import("std");
const pair = @import("pair.zig");
const advanced = @import("advanced.zig");
const generic = @import("generic.zig");
const loops = @import("loops.zig");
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

test "generic loops" {
    var buf = [_]u32{ 1, 2, 3, 4 };
    var n: usize = buf.len;
    _ = .{ &buf, &n };
    // `never_inline` keeps both concrete without `noinline`, which would give
    // them correct line tables.
    try std.testing.expectEqual(@as(u32, 0), @call(.never_inline, loops.guard, .{ u32, buf[0..n], 100 }));
    try std.testing.expectEqual(@as(u32, 1), @call(.never_inline, loops.split, .{ u32, buf[0..n], 0 }));
}
