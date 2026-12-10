pub fn answer() i32 {
    return 42; // line 2: tested, in a second test binary
}

test "answer" {
    try @import("std").testing.expectEqual(@as(i32, 42), answer());
}
