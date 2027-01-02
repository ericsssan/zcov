//! The source files of a report: where each one is, and its text.

const std = @import("std");
const builtin = @import("builtin");
const stale = @import("stale.zig");

pub const Sources = struct {
    io: std.Io,
    /// Holds the texts and paths, for as long as the report is made.
    arena: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged(File) = .empty,
    /// The test binary that paths are located for.
    binary: []const u8 = "",
    /// For sources of `binary` in a cache: path by the debug info -> where it is.
    located: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Where such a source is -> its paths by the debug info, from every binary
    /// whose capture is in the report.
    given: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,

    /// Sources larger than this are not read.
    pub const limit = 64 * 1024 * 1024;

    pub const File = union(enum) { text: [:0]const u8, unreadable: anyerror };
    /// These say nothing about the file, so it is not taken for unreadable.
    pub const Error = error{ OutOfMemory, ProcessFdQuotaExceeded, SystemFdQuotaExceeded, SystemResources };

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
            error.OutOfMemory, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => |e| return e,
            else => .{ .unreadable = err },
        };
        try self.files.put(arena, try arena.dupe(u8, path), file);
        return file;
    }

    pub fn text(self: *Sources, path: []const u8) Error!?[:0]const u8 {
        const file = try self.read(path);
        return if (file == .text) file.text else null;
    }

    /// Where the file is that the debug info puts at `given`, from `dir` and
    /// `file`. Zig names a cache inside the project relative to the build root,
    /// which the debug info does not have: its base is the directory of the root
    /// module. But Zig also puts the test binary into that cache, and for one that
    /// was run from elsewhere the debug info can still tell the `build_root`.
    pub fn locate(self: *Sources, given: []const u8, dir: []const u8, file: []const u8, build_root: ?[]const u8) error{OutOfMemory}![]const u8 {
        if (!stale.inCache(given)) return given;
        if (self.located.get(given)) |path| return path;
        const arena = self.arena.allocator();
        const key = try arena.dupe(u8, given);
        const path = try inCacheOf(arena, self.binary, dir, file) orelse
            if (build_root) |root| try std.fs.path.resolveAlloc(arena, &.{ root, dir, file }) else key;
        try self.located.put(arena, key, path);
        return path;
    }

    pub fn setBinary(self: *Sources, path: []const u8) void {
        self.binary = path;
        self.located.clearRetainingCapacity();
    }

    /// The capture of `binary` is in the report, so add its paths to `given`.
    pub fn keepPaths(self: *Sources) !void {
        var it = self.located.iterator();
        while (it.next()) |source| {
            const all = try self.given.getOrPutValue(self.arena.allocator(), source.value_ptr.*, .empty);
            for (all.value_ptr.items) |path| {
                if (std.mem.eql(u8, path, source.key_ptr.*)) break;
            } else try all.value_ptr.append(self.arena.allocator(), source.key_ptr.*);
        }
    }
};

/// The path in the cache that `binary` is in, if `dir` and `file` name that one.
fn inCacheOf(arena: std.mem.Allocator, binary: []const u8, dir: []const u8, file: []const u8) !?[]const u8 {
    if (std.fs.path.isAbsolute(dir) or std.fs.path.isAbsolute(file)) return null;
    // From the root, so that no `..` is left: the cache can be beside the project.
    const relative = try std.fs.path.resolveAlloc(arena, &.{ "/", dir, file });
    const name = stale.cacheOf(relative) orelse return null;
    const cache = stale.cacheOf(binary) orelse return null;
    if (name.len == 1 or !std.mem.endsWith(u8, cache, name)) return null;
    return try std.mem.concat(arena, u8, &.{ cache, relative[name.len..] });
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
    for ([_][]const u8{ "long.zig", "large.zig" }, [_]u64{ (64 << 20) - 1, (64 << 20) + 1 }) |name, size| {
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
        try std.testing.expectEqual((64 << 20) - 1, (try sources.text(long)).?.len);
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

/// An `Io` where no source can be looked at, for a reason that is not the file's.
pub fn testIo(comptime reason: std.Io.Dir.StatFileError) std.Io {
    const S = struct {
        var vtable: std.Io.VTable = undefined;
        fn dirStatFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
            return reason;
        }
    };
    S.vtable = std.testing.io.vtable.*;
    S.vtable.dirStatFile = S.dirStatFile;
    return .{ .userdata = std.testing.io.userdata, .vtable = &S.vtable };
}

/// Fails one allocation, unlike `std.testing.FailingAllocator`, which fails every
/// later one too: then going on after the first is not noticed.
pub const TestAllocator = struct {
    gpa: std.mem.Allocator,
    child: std.mem.Allocator = undefined,
    fail_at: ?usize = null,
    /// Of each allocation. None is resized, so that they are the same each time.
    sizes: std.ArrayList(usize) = .empty,

    pub fn allocator(self: *TestAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = std.mem.Allocator.noFree } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TestAllocator = @ptrCast(@alignCast(ctx));
        self.sizes.append(self.gpa, len) catch return null;
        return if (self.fail_at == self.sizes.items.len - 1) null else self.child.rawAlloc(len, alignment, ret_addr);
    }
};

test "what the system is short of is not the source's fault" {
    inline for (.{ error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources }) |reason| {
        var sources: Sources = .init(std.testing.allocator, testIo(reason));
        defer sources.deinit();
        try std.testing.expectError(reason, sources.read("/p/a.zig"));
        try std.testing.expectEqual(0, sources.files.count());
    }
}

test "a source in a cache is in the one of the test binary" {
    const gpa = std.testing.allocator;
    var sources: Sources = .init(gpa, std.testing.io);
    defer sources.deinit();
    const hash = "o/0fd66142b7b8fdae7aeca103fecaa5b1";
    const temp = "tmp/e48c2232a9e53650";
    const given = "/p/src/.zig-cache/" ++ hash ++ "/a.zig";
    for ([_]struct { binary: []const u8, dir: []const u8, file: []const u8 = "a.zig", path: []const u8 }{
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = ".zig-cache/" ++ hash, .path = "/p/.zig-cache/" ++ hash ++ "/a.zig" },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "./.zig-cache/" ++ temp ++ "/b", .path = "/p/.zig-cache/" ++ temp ++ "/b/a.zig" },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "", .file = ".zig-cache/" ++ hash ++ "/a.zig", .path = "/p/.zig-cache/" ++ hash ++ "/a.zig" },
        .{ .binary = "/p/build/cache/" ++ hash ++ "/test", .dir = "../build/cache/" ++ hash, .path = "/p/build/cache/" ++ hash ++ "/a.zig" },
        // A build in a directory of another cache.
        .{ .binary = "/q/.zig-cache/" ++ temp ++ "/p/.zig-cache/" ++ hash ++ "/test", .dir = ".zig-cache/" ++ hash, .path = "/q/.zig-cache/" ++ temp ++ "/p/.zig-cache/" ++ hash ++ "/a.zig" },
        // Nothing says where the cache is: not in one, or in another.
        .{ .binary = "/p/zig-out/bin/test", .dir = ".zig-cache/" ++ hash, .path = given },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "cache/" ++ hash, .path = given },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "zig-cache/" ++ hash, .path = given },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = hash, .path = given },
        // Absolute, or not in a cache itself.
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "/p/src/.zig-cache/" ++ hash, .path = given },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "/.zig-cache/" ++ hash, .path = given },
        .{ .binary = "/p/.zig-cache/" ++ hash ++ "/test", .dir = "gen", .path = given },
    }) |case| {
        sources.setBinary(case.binary);
        for (0..2) |_| try std.testing.expectEqualStrings(case.path, try sources.locate(given, case.dir, case.file, null));
    }
    // Where the binary does not tell, the build root does.
    for ([_][]const u8{ "/p/zig-out/bin/test", "/p/.zig-cache/" ++ hash ++ "/test" }) |binary| {
        sources.setBinary(binary);
        try std.testing.expectEqualStrings("/p/.zig-cache/" ++ hash ++ "/a.zig", try sources.locate(given, ".zig-cache/" ++ hash, "a.zig", "/p"));
    }
    try std.testing.expectEqualStrings("/p/src/a.zig", try sources.locate("/p/src/a.zig", ".zig-cache/" ++ hash, "a.zig", null));
}
