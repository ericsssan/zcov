// A dependency reached through b.lazyImport, for its build-time constants.
const std = @import("std");

pub const answer: i32 = 42;

pub fn build(b: *std.Build) void {
    _ = b;
}
