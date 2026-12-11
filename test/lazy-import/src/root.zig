const config = @import("config");

pub fn answer() i32 {
    return config.answer; // line 4: the value comes from the lazy dependency
}

test "answer" {
    try @import("std").testing.expectEqual(@as(i32, 42), answer());
}
