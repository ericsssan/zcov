const shared = @import("shared");

pub fn main() !void {
    if (shared.add(1, 1) != 2) return error.Wrong;
}

fn twice(x: i32) i32 {
    return shared.add(x, x); // line 8: run by the exe's tests
}

test "twice" {
    try @import("std").testing.expectEqual(@as(i32, 8), twice(4));
}
