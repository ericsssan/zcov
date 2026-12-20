pub noinline fn called(x: u32) u32 {
    return x +% 1;
}

pub export fn uncalled(x: u32) u32 {
    return x +% 2;
}
