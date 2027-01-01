pub noinline fn larger(a: *const u32, b: *const u32) u32 {
    if (a.* > b.*) {
        return a.*;
    }
    return b.*;
}
