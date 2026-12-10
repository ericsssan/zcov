pub fn double(x: i32) i32 {
    return x * 2; // line 2: tested
}

pub fn halve(x: i32) i32 {
    return @divTrunc(x, 2); // line 6: compiled, never called
}

test "double" {
    try @import("std").testing.expectEqual(@as(i32, 8), double(4));
}

comptime {
    _ = &halve;
}
