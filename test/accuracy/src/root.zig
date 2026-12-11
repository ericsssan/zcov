// Drives src/cases.zig. Every statement in these test bodies runs, so each is
// marked //@H: a `try` that succeeds must not hide the lines after it.
const std = @import("std");
const cases = @import("cases.zig");
const expectEqual = std.testing.expectEqual;

test "try and defer" {
    try expectEqual(@as(i32, 5), try cases.tryNoErr(1)); //@H
    try std.testing.expectError(error.Negative, cases.tryErr(-1)); //@H
    try cases.deferOk(false); //@H
    try std.testing.expectError(error.Boom, cases.deferErr(true)); //@H
    try expectEqual(@as(i32, 1), cases.early(5)); //@H
    try expectEqual(@as(i32, 3), cases.catchBlock(2)); //@H
}

test "branches and loops" {
    try expectEqual(@as(i32, 7), cases.ifElse(3)); //@H
    try expectEqual(@as(i32, 7), cases.braceless(7)); //@H
    try expectEqual(@as(i32, 20), cases.ifExpr(5)); //@H
    try expectEqual(@as(usize, 12), cases.loopN(4)); //@H
    try expectEqual(@as(u32, 3), cases.labeled(10)); //@H
    try expectEqual(@as(u8, 'b'), cases.safeIndex("abc", 1)); //@H
}

test "switch prongs whose first statement has a counter" {
    try expectEqual(@as(i32, 1), cases.prongGuard(0x74, 5)); //@H
    try expectEqual(@as(i32, 2), try cases.prongTry(0x74, 1)); //@H
    try expectEqual(@as(i32, -1), cases.prongGuardTaken(0x74, 1)); //@H
    try expectEqual(@as(i32, 1), cases.prongDefer(0x74, 5)); //@H
    try expectEqual(@as(i32, 2), try cases.prongErrdefer(0x74, 1)); //@H
}
