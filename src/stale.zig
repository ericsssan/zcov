//! Whether a capture still matches the binary and sources on disk.
//!
//! A .zcov file names its test binary and nothing else about the build, so the
//! report reads it against whatever is at that path now, and merges it with the
//! others by source line. A capture left from an earlier build would then count
//! runs of code that has since changed. `report` is handed its files by the
//! caller, so it checks each one, by modification time:
//!
//!   - the binary must not be newer than the capture it wrote;
//!   - no source the binary was built from may be newer than the binary.
//!
//! Test binaries of one build pass both, whatever sources they share. `zig-cov
//! test` reads only what its own run wrote and does not need this.

const std = @import("std");

/// True when the binary was replaced after the capture was written. False when
/// either cannot be read, which reading them reports.
pub fn binaryReplaced(io: std.Io, zcov_path: []const u8, bin_path: []const u8) bool {
    const capture = std.Io.Dir.cwd().statFile(io, zcov_path, .{}) catch return false;
    const binary = std.Io.Dir.cwd().statFile(io, bin_path, .{}) catch return false;
    return binary.mtime.nanoseconds > capture.mtime.nanoseconds;
}

/// Whether `path` names a source that can be edited: not something Zig wrote
/// into a cache, which is never changed in place and may since be deleted.
pub fn isEditable(path: []const u8) bool {
    return std.fs.path.isAbsolute(path) and
        std.mem.indexOf(u8, path, "/.zig-cache/o/") == null;
}

pub const Change = enum { newer, unreadable };

/// Whether the source at `path` is still the one a binary built at
/// `built` (nanoseconds) can have been built from. Null if so.
pub fn sourceChange(io: std.Io, path: []const u8, built: i96) ?Change {
    const source = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .unreadable;
    return if (source.mtime.nanoseconds > built) .newer else null;
}

fn setTime(io: std.Io, dir: std.Io.Dir, name: []const u8, seconds: i96) !void {
    var file = try dir.createFile(io, name, .{ .truncate = false });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } } });
}

test "a binary replaced after the capture is told from one that wrote it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const bin = try std.fs.path.join(gpa, &.{ dir, "bin" });
    defer gpa.free(bin);
    const capture = try std.fs.path.join(gpa, &.{ dir, "a.zcov" });
    defer gpa.free(capture);

    try setTime(io, tmp.dir, "bin", 1000);
    try setTime(io, tmp.dir, "a.zcov", 2000);
    try std.testing.expect(!binaryReplaced(io, capture, bin));
    try setTime(io, tmp.dir, "bin", 3000);
    try std.testing.expect(binaryReplaced(io, capture, bin));
}

test "a source edited or removed after the build is a change" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const source = try std.fs.path.join(gpa, &.{ dir, "a.zig" });
    defer gpa.free(source);

    const built = 2000 * std.time.ns_per_s;
    try std.testing.expectEqual(Change.unreadable, sourceChange(io, source, built).?);
    try setTime(io, tmp.dir, "a.zig", 1000);
    try std.testing.expectEqual(@as(?Change, null), sourceChange(io, source, built));
    try setTime(io, tmp.dir, "a.zig", 3000);
    try std.testing.expectEqual(Change.newer, sourceChange(io, source, built).?);
}

test "sources in a Zig cache are not checked" {
    try std.testing.expect(isEditable("/proj/src/a.zig"));
    try std.testing.expect(!isEditable("/proj/.zig-cache/o/abc/options.zig"));
    try std.testing.expect(!isEditable("std/mem.zig"));
}
