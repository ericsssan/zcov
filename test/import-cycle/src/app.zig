const lib = @import("lib");
fn run() i32 {
    return lib.total(); // line 3: run by app's tests
}

test "app" {
    try @import("std").testing.expectEqual(@as(i32, 21), run());
}
