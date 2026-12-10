pub fn negate(x: i32) i32 {
    return -x; // line 2: runs in a passing test binary
}

test "negate" {
    try @import("std").testing.expectEqual(@as(i32, -4), negate(4));
}
