//! Generic functions that both test binaries use. The compiler names their
//! instances `__func_N`, numbered separately in each binary.

/// Run by both binaries with one type: one function.
pub fn pick(comptime T: type, x: T) T {
    return x;
}

/// One binary runs one instance; the other compiles a different one, which gets
/// the same number, and never runs it: two functions, one hit.
pub fn val(comptime n: u32, x: u32) u32 {
    return x +% n;
}
