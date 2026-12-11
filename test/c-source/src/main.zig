const dep = @import("dep");

pub fn main() !void {
    if (dep.kindHalf(7) != 2) return error.Wrong;
}
