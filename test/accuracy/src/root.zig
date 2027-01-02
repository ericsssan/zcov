// Drives src/bodies.zig, src/cases.zig, src/conditions.zig and src/shared.zig. Every statement in these test bodies runs, so each is
// marked //@H: a `try` that succeeds must not hide the lines after it.
const std = @import("std");
const bodies = @import("bodies.zig");
const cases = @import("cases.zig");
const conditions = @import("conditions.zig");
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

test "bodies without code of their own" {
    var no = false; //@H
    std.mem.doNotOptimizeAway(&no);
    var yes = true; //@H
    std.mem.doNotOptimizeAway(&yes);
    var even: u32 = 2; //@H
    std.mem.doNotOptimizeAway(&even);
    var odd: u32 = 3; //@H
    std.mem.doNotOptimizeAway(&odd);
    const xs = [2]u64{ 5, 6 };
    const ys = [2]?u32{ 5, 6 };
    try expectEqual(@as(u64, 7), cases.selectNever(no, 7, 8)); //@H
    try expectEqual(@as(u64, 8), cases.selectRun(yes, 7, 8)); //@H
    try expectEqual(@as(u64, 7), cases.selectLoopNever(&xs, even, 7, 8)); //@H
    try expectEqual(@as(u64, 8), cases.selectLoopRun(&xs, odd, 7, 8)); //@H
    try expectEqual(@as(?u32, 7), cases.selectBracedNever(&ys, even, 7)); //@H
    try expectEqual(@as(?u32, 6), cases.selectBracedRun(&ys, odd, 7)); //@H
    try expectEqual(@as(?u32, 7), cases.selectBothNever(&ys, even, 7)); //@H
    try expectEqual(@as(?u32, 6), cases.selectBothRun(&ys, odd, 7)); //@H
    try expectEqual(@as(?u32, 7), cases.selectNestedNever(&ys, even, 7)); //@H
    try expectEqual(@as(?u32, 6), cases.selectNestedRun(&ys, odd, 7)); //@H
    try expectEqual(@as(?u32, 7), cases.selectCallNever(&ys, even, 7, 8)); //@H
    try expectEqual(@as(?u32, 8), cases.selectCallRun(&ys, odd, 7, 8)); //@H
    var out: ?u32 = null;
    try expectEqual(@as(?u32, 7), cases.selectOpposite(no, 7, 8, &out)); //@H
    try expectEqual(@as(?u32, 7), out); //@H
}

test "bodies whose code moved, and bodies left early" {
    var no = false; //@H
    std.mem.doNotOptimizeAway(&no);
    var yes = true; //@H
    std.mem.doNotOptimizeAway(&yes);
    var even: u32 = 2; //@H
    std.mem.doNotOptimizeAway(&even);
    var odd: u32 = 201; //@H
    std.mem.doNotOptimizeAway(&odd);
    var none: ?u64 = null; //@H
    std.mem.doNotOptimizeAway(&none);
    var out: u64 = 0;
    const xs = [2]u64{ 5, 6 };
    try std.testing.expect(cases.storesNever(&xs, even, 7, 8) == 7); //@H
    try std.testing.expect(cases.storesRun(&xs, odd, 7, 8) == 0); //@H
    try std.testing.expect(cases.deferNever(&xs, even, 7, 8) == 7); //@H
    try std.testing.expect(cases.deferRun(&xs, odd, 7, 8) == 8); //@H
    try std.testing.expect(cases.loopBodyNever(&xs, even, 7, 8) == 7); //@H
    try std.testing.expect(cases.loopBodyRun(&xs, odd, 7, 8) == 8); //@H
    try std.testing.expect(cases.breakValueNever(&xs, even, 7, 8) == 7); //@H
    try std.testing.expect(cases.breakValueRun(&xs, odd, 7, 8) == 8); //@H
    try std.testing.expect(cases.returnBefore(&xs, &odd, yes, 8, &out) == 8); //@H
    try std.testing.expect(cases.returnBeforeNot(&xs, &odd, no, 8, &out) == 0); //@H
    try std.testing.expect(cases.switchBefore(&xs, &odd, yes, 9, &out) == 9); //@H
    try std.testing.expect(cases.orelseBefore(&xs, &none, odd, 8) == 8); //@H
    try std.testing.expect(cases.elseRuns(&xs, no, 7, 8) == 24); //@H
    try std.testing.expect(cases.negatedOr(&xs, &odd, even) == 2); //@H
    try std.testing.expect(cases.comptimeCondition(u64, no, 7) == 8); //@H
    try std.testing.expect(cases.inlineCallAfter(&xs, &odd, yes, 7) == 8); //@H
    try std.testing.expect(cases.payload(&xs, &none, 8) == 10); //@H
}

test "conditions that share a line, and conditions in two places" {
    var on = true; //@H
    std.mem.doNotOptimizeAway(&on);
    var off = false; //@H
    std.mem.doNotOptimizeAway(&off);
    var n = [4]u32{ 0, 1, 2, 2 };
    std.mem.doNotOptimizeAway(&n);
    var r: u64 = 0; //@H
    for ([_]u32{ n[0], n[2] }) |a| { //@H
        cases.elseIfNever(a, &r); //@H
        cases.elseIfValueNever(a, &r); //@H
        cases.returnThenIfNever(a, &r); //@H
    }
    try std.testing.expect(r == 12); //@H
    for ([_]u32{ n[0], n[1] }) |a| { //@H
        cases.elseIfRun(a, &r); //@H
        cases.elseIfValueRun(a, &r); //@H
        cases.returnThenIfRun(a, &r); //@H
    }
    cases.elseIfLoopNever(n[1..3], &r); //@H
    cases.elseIfLoopRun(n[0..2], &r); //@H
    cases.forIfNever(n[0..2], &r); //@H
    cases.forIfRun(n[0..2], &r); //@H
    cases.guardsNever(&off, &r); //@H
    cases.guardsRun(&on, &r); //@H
}

test "conditions that have branches, and share a line with others" {
    var on: bool = true;
    var off: bool = false;
    var zero: u32 = 0;
    var one: u32 = 1;
    var two: usize = 2;
    var none: ?u32 = null;
    var failed: error{Full}!u32 = error.Full;
    var full: error{Full}!void = error.Full;
    var xs: [2]u32 = .{ 5, 6 };
    std.mem.doNotOptimizeAway(.{ &on, &off, &zero, &one, &two, &none, &failed, &full, &xs });
    var r: u64 = 0; //@H
    conditions.payloadCatch(one, &r); //@H
    conditions.payloadCatchNever(none, &r); //@H
    conditions.valueCatch(on, full, &r); //@H
    conditions.valueCatchNever(off, full, &r); //@H
    conditions.innerElse(on, &off, &r); //@H
    conditions.innerElseNever(off, &off, &r); //@H
    conditions.innerFirst(on, &on, &r); //@H
    conditions.elseFor(off, &xs, &r); //@H
    conditions.elseForNever(on, &xs, &r); //@H
    conditions.elseWhile(off, &xs, &r); //@H
    conditions.elseWhileNever(on, &xs, &r); //@H
    conditions.argumentCatch(on, &failed, &r); //@H
    conditions.argumentCatchNever(off, &failed, &r); //@H
    conditions.argumentOrelse(on, &none, &r); //@H
    conditions.argumentOrelseNever(off, &none, &r); //@H
    conditions.argumentIf(on, &on, &r); //@H
    conditions.argumentIfNever(off, &on, &r); //@H
    conditions.comptimeGuard(one, &r); //@H
    conditions.comptimeGuardNever(zero, &r); //@H
    conditions.comptimeFor(two, &xs, &r); //@H
    conditions.comptimeForNever(zero, &xs, &r); //@H
    conditions.comptimeElse(off, &r); //@H
    conditions.comptimeElseNever(on, &r); //@H
    conditions.negated(off, &off, &r); //@H
    conditions.negatedNever(off, &on, &r); //@H
    conditions.ifInside(on, &on, &r); //@H
    conditions.ifInsideNever(off, &on, &r); //@H
    conditions.inlineOperand(on, on, &r); //@H
    conditions.inlineOperandNever(on, off, &r); //@H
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

test "the line after a body" {
    var on = true;
    var off = false;
    std.mem.doNotOptimizeAway(.{ &on, &off });
    var r: u64 = 0; //@H
    r +%= bodies.loopElseNever(&.{ 4, 5 }, 5); //@H
    r +%= bodies.loopElseRun(&.{ 4, 5 }, 6); //@H
    r +%= bodies.loopElseCallNever(0); //@H
    r +%= bodies.loopElseCallRun(9); //@H
    r +%= bodies.lastBreakNever(0); //@H
    r +%= bodies.lastBreakRun(2); //@H
    bodies.deferIfNever(off); //@H
    bodies.deferIfRun(on); //@H
    bodies.elseInlinedNever(0, &r); //@H
    bodies.elseInlinedRun(1, &r); //@H
    bodies.lastReturnNever(&.{ 0, 1 }, on); //@H
    bodies.lastReturnRun(&.{ 0, 1 }, off); //@H
    bodies.lastOrelseNever(&.{ 0, 1 }, on); //@H
    bodies.lastOrelseRun(&.{ 0, 1 }, off); //@H
    bodies.lastCatchNever(&.{ 0, 1 }, on); //@H
    bodies.lastCatchRun(&.{ 0, 1 }, off); //@H
    bodies.elseIfReturnNever(on, off, off, &r); //@H
    bodies.elseIfReturnRun(off, off, on, &r); //@H
    bodies.switchInLoopNever(1); //@H
    bodies.switchInLoopRun(7); //@H
    std.mem.doNotOptimizeAway(r);
}
