// Drives src/cases.zig and src/shared.zig. Every statement in these test bodies runs, so each is
// marked //@H: a `try` that succeeds must not hide the lines after it.
const std = @import("std");
const cases = @import("cases.zig");
const cpu = @import("cpu.zig");
const shared = @import("shared.zig");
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

test "inlined calls" {
    // Unknown to the optimiser, so the branches stay in the binary.
    var no = false; //@H
    std.mem.doNotOptimizeAway(&no);
    var seven: u64 = 7; //@H
    std.mem.doNotOptimizeAway(&seven);
    var none: []const u64 = &.{};
    std.mem.doNotOptimizeAway(&none);
    try expectEqual(@as(usize, 3), try cases.deferredInline("abc")); //@H
    try expectEqual(@as(u64, 7), cases.neverInlined(no, seven)); //@H
    cases.neverIteratedInline(none); //@H
    try expectEqual(false, cases.shortCircuitInline(no, seven)); //@H
    try expectEqual(@as(u64, 10), cases.oneArmInline(no, seven)); //@H
}

test "a plain branch" {
    var twenty: u32 = 20;
    std.mem.doNotOptimizeAway(&twenty);
    try expectEqual(@as(u32, 1), cpu.classify(twenty)); //@H
}

test "switch prongs whose first statement has a counter" {
    try expectEqual(@as(i32, 1), cases.prongGuard(0x74, 5)); //@H
    try expectEqual(@as(i32, 2), try cases.prongTry(0x74, 1)); //@H
    try expectEqual(@as(i32, -1), cases.prongGuardTaken(0x74, 1)); //@H
    try expectEqual(@as(i32, 1), cases.prongDefer(0x74, 5)); //@H
    try expectEqual(@as(i32, 2), try cases.prongErrdefer(0x74, 1)); //@H
}

test "code shared between paths" {
    shared.elseLast(0); //@H
    try expectEqual(@as(u32, 7), shared.elseValue(0)); //@H
    const s: shared.Triple = .{ .x = 0, .y = 9, .z = 9 };
    try expectEqual(@as(u32, 0), shared.andSkipped(&s)); //@H
    try expectEqual(true, shared.orSkipped(&s)); //@H
    try expectEqual(@as(u32, 1), shared.andRun(&s)); //@H
    try expectEqual(false, shared.orRun(&s)); //@H
    var zero: u32 = 0; //@H
    _ = &zero;
    // An optimised build merges this test's error paths into one counter
    // increment; that must not make the lines after them read as missed (#70).
    shared.braceless(zero, &.{}); //@H
    shared.fallbacks(zero +% 3); //@H
    shared.underscore(zero); //@H
    shared.disproven(zero, &.{ 1, 2 }); //@H
    shared.rangeAfterEmptyElse(zero); //@H
    shared.mixedUnderscore(zero); //@H
    shared.namedLast(error.First); //@H
    _ = shared.namedLastValue(error.First); //@H
}

test "lines shared with a closing brace, and operands that open a body" {
    var zero: u32 = 0; //@H
    _ = &zero;
    shared.elseArms(zero); //@H
    shared.elseArmsSkipped(zero); //@H
    shared.lastElseSkipped(zero); //@H
    const s: shared.Triple = .{ .x = 0, .y = 9, .z = 9 };
    try expectEqual(true, shared.operandFirst(&s, zero)); //@H
    try expectEqual(true, shared.operandBraces(&s, zero)); //@H
}

test "labeled switches with continue" {
    var zero: u32 = 0; //@H
    _ = &zero;
    shared.continued(.push); //@H
    shared.continuedInt(zero); //@H
}
