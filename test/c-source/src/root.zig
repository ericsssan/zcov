extern fn clamp(x: c_int, lo: c_int, hi: c_int) c_int;
const dep = @import("dep");
pub fn clampTen(x: i32) i32 {
    return clamp(x, 0, 10); // line 4: Zig code calling the root module's C
}

test "clamp" {
    const t = @import("std").testing;
    try t.expectEqual(@as(i32, 10), clampTen(42));
    try t.expectEqual(@as(c_int, 2), dep.kind(7));
}
