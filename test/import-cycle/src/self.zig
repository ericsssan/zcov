const self = @import("self");
pub fn one() i32 {
    return 1; // line 3: run by this module's own tests
}

test "self" {
    try @import("std").testing.expectEqual(@as(i32, 1), self.one());
}
