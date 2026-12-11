pub fn square(x: i32) i32 {
    return x * x; // line 2: run by the native tests
}

test "square" {
    try @import("std").testing.expectEqual(@as(i32, 9), square(3));
}
