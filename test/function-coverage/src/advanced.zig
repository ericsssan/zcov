const inline_source = @import("inline_only.zig");

pub const A = struct {
    pub noinline fn same(x: u32) u32 {
        return x +% 1;
    }
};

const B = struct {
    noinline fn same(x: u32) u32 {
        return x +% 2;
    }
};

pub export fn retained(x: u16) u32 {
    return B.same(x) +% generic(x);
}

pub noinline fn generic(x: anytype) u32 {
    return @as(u32, x) +% 3;
}

pub noinline fn callInline(x: u32) u32 {
    return inline_source.onlyInline(x);
}
