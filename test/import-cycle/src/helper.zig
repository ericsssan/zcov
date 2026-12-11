const lib = @import("lib");
pub fn extra() i32 {
    return lib.base() * 2; // line 3: run by every test but self's
}

test "helper" {
    try @import("std").testing.expectEqual(@as(i32, 20), extra());
}
