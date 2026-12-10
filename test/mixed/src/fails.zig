pub fn triple(x: i32) i32 {
    return x * 3; // line 2: runs, then the test's expectation fails
}

test "triple (fails on purpose)" {
    try @import("std").testing.expectEqual(@as(i32, 10), triple(3));
}
