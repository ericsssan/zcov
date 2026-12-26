const std = @import("std");

pub fn declare(b: *std.Build) struct { bool, ?[]const u8 } {
    return .{
        b.option(bool, "coverage", "Enable zig-cov") orelse false,
        b.option([]const u8, "coverage-rt", "zig-cov-rt path"),
    };
}
