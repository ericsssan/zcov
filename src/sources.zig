//! The source files of a report: where each one is, and its text.

const std = @import("std");
const builtin = @import("builtin");
const stale = @import("stale.zig");

pub const Sources = struct {
    io: std.Io,
    /// Holds the texts and paths, for as long as the report is made.
    arena: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged(File) = .empty,
    /// Path by the debug info -> where the file is, for sources in a cache.
    cached: std.StringHashMapUnmanaged(Cached) = .empty,
    /// Counts the captures, to tell which of them gave a path.
    capture: usize = 0,

    /// Sources larger than this are not read.
    pub const limit = 64 * 1024 * 1024;

    pub const File = union(enum) { text: [:0]const u8, unreadable: anyerror };
    pub const Cached = struct { path: []const u8, capture: usize };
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

    /// Where the file is that the debug info puts at `given`, which is `file` in
    /// `dir` in `comp_dir`. A cache inside the project is named relative to the
    /// build root, but `comp_dir` is the directory of the root module. So look
    /// for the relative part, which has a hash, in the directories above.
    pub fn locate(self: *Sources, given: []const u8, comp_dir: []const u8, dir: []const u8, file: []const u8) error{OutOfMemory}![]const u8 {
        if (std.fs.path.isAbsolute(dir) or std.fs.path.isAbsolute(file)) return given;
        if (!stale.inCache(dir) and !stale.inCache(file)) return given;
        const arena = self.arena.allocator();
        const entry = try self.cached.getOrPut(arena, given);
        if (!entry.found_existing) {
            errdefer self.cached.removeByPtr(entry.key_ptr);
            const key = try arena.dupe(u8, given);
            entry.key_ptr.* = key;
            entry.value_ptr.path = key;
            var above: ?[]const u8 = if (isFile(self.io, given)) null else std.fs.path.dirname(comp_dir);
            while (above) |root| : (above = std.fs.path.dirname(root)) {
                const path = try std.fs.path.resolveAlloc(arena, &.{ root, dir, file });
                if (!isFile(self.io, path)) continue;
                entry.value_ptr.path = path;
                break;
            }
        }
        entry.value_ptr.capture = self.capture;
        return entry.value_ptr.path;
    }
};

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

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

test "a source in a cache is found from the directories above its module" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hash = "o/0fd66142b7b8fdae7aeca103fecaa5b1";
    const temp = "tmp/e48c2232a9e53650";
    for ([_][]const u8{ ".zig-cache/" ++ hash, "build/cache/" ++ hash, ".zig-cache/" ++ temp, "src/own/" ++ hash, "own/" ++ hash, "gen" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir, "a.zig" }), .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    // The module's directory, the relative part, and where the file is.
    for ([_][3][]const u8{
        .{ "src/quic", ".zig-cache/" ++ hash, ".zig-cache/" ++ hash },
        .{ "src", "build/cache/" ++ hash, "build/cache/" ++ hash },
        .{ ".zig-cache/" ++ temp, ".zig-cache/" ++ temp, ".zig-cache/" ++ temp },
        .{ "src", "../.zig-cache/" ++ hash, ".zig-cache/" ++ hash },
        // Right as it is, nowhere, and not in a cache.
        .{ "src", "own/" ++ hash, "src/own/" ++ hash },
        .{ "src", ".zig-cache/o/1fd66142b7b8fdae7aeca103fecaa5b1", "src/.zig-cache/o/1fd66142b7b8fdae7aeca103fecaa5b1" },
        .{ "src", "gen", "src/gen" },
    }) |case| {
        const comp_dir = try std.fs.path.join(arena, &.{ root, case[0] });
        const given = try std.fs.path.resolve(arena, &.{ comp_dir, case[1], "a.zig" });
        const want = try std.fs.path.join(arena, &.{ root, case[2], "a.zig" });
        for (0..2) |_| try std.testing.expectEqualStrings(want, try sources.locate(given, comp_dir, case[1], "a.zig"));
    }
}
