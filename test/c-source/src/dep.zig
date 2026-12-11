const plain = @import("plain");
pub extern fn kind(x: c_int) c_int;
pub fn kindHalf(x: i32) i32 {
    return plain.half(kind(x) * 2); // line 4: Zig code in the module that has C
}
