pub fn add(a: i32, b: i32) i32 {
    return a + b; // line 2: run by the library's tests and the exe's
}

test "add" {
    try @import("std").testing.expectEqual(@as(i32, 5), add(2, 3));
}
