const helper = @import("helper");
pub fn base() i32 {
    return 10; // line 3: run through helper.extra
}
pub fn total() i32 {
    return helper.extra() + 1; // line 6: run by lib's and app's tests
}

test "lib" {
    try @import("std").testing.expectEqual(@as(i32, 21), total());
}
