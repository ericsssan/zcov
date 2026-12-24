const std = @import("std");

pub fn double(x: u32) u32 {
    return x * 2;
}

pub fn unused(x: u32) u32 {
    const y = x + 1;
    return y * 3;
}

test "double" {
    const Helper = struct {
        fn run(x: u32) u32 {
            return double(x);
        }
    };
    const text =
        \\}
    ;
    if (text.len > 0) {
        try std.testing.expectEqual(4, Helper.run(2));
    }
}

test {
    _ = &unused;
    try std.testing.expectEqual(2, double(1));
}
