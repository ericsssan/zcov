//! The text of the source files of a report.

const std = @import("std");
const builtin = @import("builtin");

pub const Sources = struct {
    io: std.Io,
    /// Holds the texts, for as long as the report is made.
    arena: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged(File) = .empty,

    /// Sources larger than this are not read.
    pub const limit = 64 * 1024 * 1024;

    pub const File = union(enum) { text: [:0]const u8, unreadable: anyerror };
    /// These say nothing about the file, so it is not taken for unreadable.
    pub const Error = error{ OutOfMemory, ProcessFdQuotaExceeded, SystemFdQuotaExceeded };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Sources {
        return .{ .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Sources) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The text of the file at `path`, or why there is none. Every caller gets
    /// the same answer, whatever happens to the file meanwhile.
    pub fn read(self: *Sources, path: []const u8) Error!File {
        if (self.files.get(path)) |file| return file;
        const arena = self.arena.allocator();
        const file: File = if (readRegular(self.io, arena, path)) |found| .{ .text = found } else |err| switch (err) {
            error.OutOfMemory, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => |e| return e,
            else => .{ .unreadable = err },
        };
        try self.files.put(arena, try arena.dupe(u8, path), file);
        return file;
    }

    pub fn text(self: *Sources, path: []const u8) Error!?[:0]const u8 {
        return switch (try self.read(path)) {
            .text => |found| found,
            .unreadable => null,
        };
    }
};

fn readRegular(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    // Opening a named pipe would wait for a writer.
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .file) return error.NotRegularFile;
    return std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(Sources.limit), .of(u8), 0);
}

test "a source is read once, and one that is not a file is never opened" {
    if (!builtin.link_libc) return error.SkipZigTest; // for mkfifo
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const a = try std.fs.path.join(arena, &.{ dir, "a.zig" });
    const gone = try std.fs.path.join(arena, &.{ dir, "gone.zig" });
    const pipe = try std.fs.path.joinZ(arena, &.{ dir, "pipe.zig" });
    const large = try std.fs.path.join(arena, &.{ dir, "large.zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "one" });
    try std.testing.expectEqual(0, mkfifo(pipe, 0o600));
    const long = try std.fs.path.join(arena, &.{ dir, "long.zig" });
    for ([_][]const u8{ "long.zig", "large.zig" }, [_]u64{ 9 << 20, (64 << 20) + 1 }) |name, size| {
        var file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.setLength(io, size);
    }

    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    for (0..2) |_| {
        try std.testing.expectEqualStrings("one", (try sources.text(a)).?);
        try std.testing.expectEqual(error.FileNotFound, (try sources.read(gone)).unreadable);
        try std.testing.expectEqual(error.NotRegularFile, (try sources.read(pipe)).unreadable);
        try std.testing.expectEqual(error.NotRegularFile, (try sources.read(dir)).unreadable);
        try std.testing.expectEqual(9 << 20, (try sources.text(long)).?.len);
        try std.testing.expectEqual(error.StreamTooLong, (try sources.read(large)).unreadable);
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "two" });
        try tmp.dir.writeFile(io, .{ .sub_path = "gone.zig", .data = "back" });
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "running out of memory or files does not make a source unreadable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "one" });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", gpa);
    defer gpa.free(path);

    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    var without_memory: Sources = .init(failing.allocator(), io);
    defer without_memory.deinit();
    try std.testing.expectError(error.OutOfMemory, without_memory.read(path));

    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    const old = try std.posix.getrlimit(.NOFILE);
    try std.posix.setrlimit(.NOFILE, .{ .cur = 0, .max = old.max });
    const got = sources.read(path);
    try std.posix.setrlimit(.NOFILE, old);
    try std.testing.expectError(error.ProcessFdQuotaExceeded, got);
    try std.testing.expectEqualStrings("one", (try sources.text(path)).?);
}
