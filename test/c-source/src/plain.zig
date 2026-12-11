pub fn half(x: i32) i32 {
    return @divTrunc(x, 2); // line 2: plain Zig, imported by dep and by the root
}
