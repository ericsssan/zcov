extern fn clamp(x: c_int, lo: c_int, hi: c_int) c_int;
const dep = @import("dep");
const plain = @import("plain");
pub fn clampTen(x: i32) i32 {
    return clamp(x, 0, 10); // line 5: Zig code calling the root module's C
}

test "clamp" {
    const t = @import("std").testing;
    try t.expectEqual(@as(i32, 10), clampTen(42));
    try t.expectEqual(@as(i32, 2), dep.kindHalf(7));
    try t.expectEqual(@as(i32, 5), plain.half(10));
}
