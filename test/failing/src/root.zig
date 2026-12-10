// Integration test project whose tests fail: one returns an error, one panics.
// zig-cov must still write a report, keep the coverage of the process that
// panicked, and exit non-zero. Line numbers are checked by integration_test.zig.
const std = @import("std");

fn usedByPassingTest(x: i32) i32 {
    return x * 2; // line 7: hit
}

fn usedBeforePanic(x: u8) u8 {
    return x +% 1; // line 11: hit only in the process that panics
}

fn neverCalled(x: i32) i32 {
    return x + 1; // line 15: miss
}

test "passes" {
    try std.testing.expectEqual(@as(i32, 4), usedByPassingTest(2));
}

test "fails" {
    try std.testing.expectEqual(@as(i32, 5), usedByPassingTest(2));
}

test "panics" {
    var x: u8 = usedBeforePanic(254);
    x += 1; // overflows: panic, then SIGABRT
    _ = &x;
}

comptime {
    _ = &neverCalled;
}
