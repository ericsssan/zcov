//! Binary format for .zcov coverage data files.
//!
//! Layout:
//!   Magic:      [4]u8  = "ZCOV"
//!   Version:    u32    = 2 (little-endian throughout)
//!   Slide:      i64    = ASLR slide: subtract from stored PCs to get virtual addrs
//!   NumPCs:     u32    = number of instrumented blocks
//!   BinPathLen: u16    = byte length of the binary path string
//!   BinPath:    [BinPathLen]u8
//!   PCs:        [NumPCs]u64 = runtime address of every instrumented block
//!   Counts:     [NumPCs]u8  = execution count per block, modulo 256: the
//!                             compiler's counters wrap, so a block that ran
//!                             a multiple of 256 times reads as 0
//!
//! PCs covers *every* instrumented block, not just the executed ones: a block
//! with count 0 is a real miss. Recording the whole table is what lets the
//! reporter tell "never ran" apart from "no code here", and its entries mark
//! block boundaries so an executed block can be expanded across its lines.

const std = @import("std");

pub const magic: [4]u8 = "ZCOV".*;
pub const version: u32 = 2;

pub const Header = extern struct {
    magic: [4]u8,
    version: u32,
    /// ASLR slide. Subtract from each PC to obtain the virtual address as
    /// stored in DWARF debug information.
    slide: i64,
    /// Number of instrumented blocks; both the PC and count arrays have this
    /// many entries.
    num_pcs: u32,
    /// Byte length of the binary path string.
    bin_path_len: u16,
};

pub const WriteError = error{
    BinPathTooLong,
    CountMismatch,
    /// A file already exists at the path. The writer never replaces one.
    FileExists,
    WriteError,
} || std.mem.Allocator.Error;

// libc file operations (available since runtime links libc)
const CFile = opaque {};
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*CFile;
extern "c" fn fclose(stream: *CFile) c_int;
extern "c" fn fwrite(ptr: *const anyopaque, size: usize, count: usize, stream: *CFile) usize;
extern "c" fn fread(ptr: *anyopaque, size: usize, count: usize, stream: *CFile) usize;

/// Suffix of the temporary file a .zcov is written to before it is moved into
/// place: `coverage-<pid>.zcov` is first written as `coverage-<pid>.zcov.tmp`.
/// The name does not end in `.zcov`, so directory scans that collect `*.zcov`
/// never pick up a file that is still being written, or one left behind by a
/// process that was killed mid-write (SIGKILL, or a writer stuck past the
/// fatal-signal deadline). Such a leftover is harmless: nothing reads it, and
/// the next process that gets the same PID removes it before writing. It can
/// be deleted at any time with `rm coverage-*.zcov.tmp`.
pub const tmp_suffix = ".tmp";

/// Write a .zcov file to `path`. `pcs` are the runtime (slid) addresses of every
/// instrumented block and `counts` their execution counts, index for index.
/// `slide` is the ASLR slide for the current process.
/// `bin_path` is the absolute path to the test binary.
/// Note: path must be null-terminated (caller provides a buf with room for sentinel).
///
/// Uses only open(2), write(2), close(2), link(2), unlink(2), faccessat(2) and
/// rename(2), with no allocation and no stdio buffering, so the runtime can
/// call it from a signal handler.
///
/// The data goes to `path` ++ `tmp_suffix` first and is moved to `path` only
/// once complete, so a partial file is never visible under the final name.
///
/// O_NOFOLLOW: if the temporary name is a symlink the write fails rather than
/// going wherever the link points.
///
/// Never replaces: if anything already exists at `path` (another process's
/// .zcov, a planted file or symlink) the write fails with error.FileExists and
/// leaves it alone. The move is link(2), which fails rather than replace; on a
/// filesystem without hard links it falls back to rename(2) after checking,
/// without following symlinks, that `path` does not exist.
pub fn write(
    path: [:0]const u8,
    slide: i64,
    bin_path: []const u8,
    pcs: []const u64,
    counts: []const u8,
) WriteError!void {
    if (bin_path.len > std.math.maxInt(u16)) return error.BinPathTooLong;
    if (pcs.len != counts.len) return error.CountMismatch;

    var tmp_buf: [std.fs.max_path_bytes + tmp_suffix.len + 1]u8 = undefined;
    if (path.len + tmp_suffix.len >= tmp_buf.len) return error.WriteError;
    @memcpy(tmp_buf[0..path.len], path);
    @memcpy(tmp_buf[path.len..][0..tmp_suffix.len], tmp_suffix);
    tmp_buf[path.len + tmp_suffix.len] = 0;
    const tmp_path: [:0]const u8 = tmp_buf[0 .. path.len + tmp_suffix.len :0];

    // Refuse early, before writing anything, if the final name is taken.
    if (existsNoFollow(path)) return error.FileExists;

    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    var fd = std.c.open(tmp_path.ptr, flags, @as(c_uint, 0o644));
    if (fd < 0 and std.posix.errno(fd) == .EXIST) {
        // A leftover from an earlier process with this PID that was killed
        // mid-write (only one live process has this PID, and it writes once).
        // unlink removes a symlink itself, never its target.
        _ = std.c.unlink(tmp_path.ptr);
        fd = std.c.open(tmp_path.ptr, flags, @as(c_uint, 0o644));
    }
    if (fd < 0) return switch (std.posix.errno(fd)) {
        .EXIST => error.FileExists,
        else => error.WriteError,
    };
    var fd_open = true;
    errdefer {
        // Leave no partial file behind; close and unlink are both
        // async-signal-safe. The file is ours: O_EXCL just created it.
        if (fd_open) _ = std.c.close(fd);
        _ = std.c.unlink(tmp_path.ptr);
    }

    const hdr = Header{
        .magic = magic,
        .version = version,
        .slide = slide,
        .num_pcs = @intCast(pcs.len),
        .bin_path_len = @intCast(bin_path.len),
    };

    try writeAll(fd, std.mem.asBytes(&hdr));
    try writeAll(fd, bin_path);
    try writeAll(fd, std.mem.sliceAsBytes(pcs));
    try writeAll(fd, counts);
    fd_open = false;
    if (std.c.close(fd) != 0) return error.WriteError;

    try publish(tmp_path, path);
}

extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
extern "c" fn faccessat(dirfd: std.c.fd_t, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;

/// Whether anything (including a dangling symlink) exists at `path`.
fn existsNoFollow(path: [:0]const u8) bool {
    return faccessat(std.c.AT.FDCWD, path.ptr, std.c.F_OK, std.c.AT.SYMLINK_NOFOLLOW) == 0;
}

/// Move the complete temporary file to its final name without replacing
/// anything there. The caller's errdefer removes `tmp_path` on failure.
fn publish(tmp_path: [:0]const u8, path: [:0]const u8) WriteError!void {
    if (std.c.link(tmp_path.ptr, path.ptr) == 0) {
        _ = std.c.unlink(tmp_path.ptr);
        return;
    }
    switch (std.posix.errno(-1)) {
        .EXIST => return error.FileExists,
        // No hard links on this filesystem (FAT, some network shares).
        .PERM, .OPNOTSUPP, .NOSYS, .MLINK => {},
        else => return error.WriteError,
    }
    if (existsNoFollow(path)) return error.FileExists;
    if (rename(tmp_path.ptr, path.ptr) != 0) return error.WriteError;
}

fn writeAll(fd: std.c.fd_t, bytes: []const u8) error{WriteError}!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.WriteError;
        }
        if (n == 0) return error.WriteError;
        rest = rest[@intCast(n)..];
    }
}

pub const ReadError = error{
    InvalidMagic,
    UnsupportedVersion,
    EndOfStream,
    Overflow,
} || std.Io.Reader.Error || std.mem.Allocator.Error || std.Io.File.OpenError;

pub const ZcovData = struct {
    slide: i64,
    bin_path: []u8,
    /// Runtime address of every instrumented block.
    pcs: []u64,
    /// Execution count per block, parallel to `pcs`. 0 means the block never ran.
    counts: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ZcovData) void {
        self.allocator.free(self.bin_path);
        self.allocator.free(self.pcs);
        self.allocator.free(self.counts);
        self.* = undefined;
    }

    /// Addresses of the blocks that executed at least once.
    pub fn hitPcs(self: *const ZcovData, allocator: std.mem.Allocator) ![]u64 {
        var n: usize = 0;
        for (self.counts) |c| if (c != 0) {
            n += 1;
        };
        const out = try allocator.alloc(u64, n);
        var i: usize = 0;
        for (self.pcs, self.counts) |pc, c| {
            if (c == 0) continue;
            out[i] = pc;
            i += 1;
        }
        return out;
    }
};

/// Read a .zcov file. Caller owns the returned ZcovData (call deinit).
pub fn read(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ReadError!ZcovData {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var fr = file.reader(io, &.{});

    var hdr: Header = undefined;
    fr.interface.readSliceAll(std.mem.asBytes(&hdr)) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        else => |e| return e,
    };

    if (!std.mem.eql(u8, &hdr.magic, &magic)) return error.InvalidMagic;
    if (hdr.version != version) return error.UnsupportedVersion;

    const bin_path = try allocator.alloc(u8, hdr.bin_path_len);
    errdefer allocator.free(bin_path);
    if (bin_path.len > 0) {
        fr.interface.readSliceAll(bin_path) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => |e| return e,
        };
    }

    const pcs = try allocator.alloc(u64, hdr.num_pcs);
    errdefer allocator.free(pcs);
    if (pcs.len > 0) {
        fr.interface.readSliceAll(std.mem.sliceAsBytes(pcs)) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => |e| return e,
        };
    }

    const counts = try allocator.alloc(u8, hdr.num_pcs);
    errdefer allocator.free(counts);
    if (counts.len > 0) {
        fr.interface.readSliceAll(counts) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => |e| return e,
        };
    }

    return ZcovData{
        .slide = hdr.slide,
        .bin_path = bin_path,
        .pcs = pcs,
        .counts = counts,
        .allocator = allocator,
    };
}

/// A path to `name` inside `tmp`, NUL-terminated, in `buf`.
fn tmpPath(tmp: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes + 1]u8, name: []const u8) ![:0]const u8 {
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir_path, name }, 0);
}

test "zcov_format write produces valid header bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-hdr.zcov");
    const pcs = [_]u64{ 0x1000, 0x2000, 0x3000 };
    const counts = [_]u8{ 1, 0, 7 };
    const bin = "/usr/bin/test-bin";
    _ = std.c.unlink(path.ptr);
    try write(path, -256, bin, &pcs, &counts);

    const f = fopen(path.ptr, "rb") orelse return error.TestFailed;
    defer _ = fclose(f);

    var hdr: Header = undefined;
    try std.testing.expectEqual(@as(usize, 1), fread(@ptrCast(&hdr), @sizeOf(Header), 1, f));
    try std.testing.expectEqualSlices(u8, &magic, &hdr.magic);
    try std.testing.expectEqual(version, hdr.version);
    try std.testing.expectEqual(@as(i64, -256), hdr.slide);
    try std.testing.expectEqual(@as(u32, 3), hdr.num_pcs);
    try std.testing.expectEqual(@as(u16, bin.len), hdr.bin_path_len);
}

test "zcov_format write empty pcs produces zero num_pcs in header" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-empty.zcov");
    _ = std.c.unlink(path.ptr);
    try write(path, 0, "/bin/empty", &.{}, &.{});

    const f = fopen(path.ptr, "rb") orelse return error.TestFailed;
    defer _ = fclose(f);

    var hdr: Header = undefined;
    _ = fread(@ptrCast(&hdr), @sizeOf(Header), 1, f);
    try std.testing.expectEqualSlices(u8, &magic, &hdr.magic);
    try std.testing.expectEqual(@as(u32, 0), hdr.num_pcs);
}

test "zcov_format write returns error for bin_path exceeding u16 max" {
    const alloc = std.testing.allocator;
    const too_long = try alloc.alloc(u8, std.math.maxInt(u16) + 1);
    defer alloc.free(too_long);
    @memset(too_long, 'x');
    try std.testing.expectError(
        error.BinPathTooLong,
        write("/nonexistent/zcov-unit-toolong.zcov", 0, too_long, &.{}, &.{}),
    );
}

test "zcov_format round-trip: read back matches what was written" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-roundtrip.zcov");
    const pcs_in = [_]u64{ 0xdeadbeef, 0xcafebabe, 0x12345678 };
    const counts_in = [_]u8{ 3, 0, 255 };
    const bin_in = "/usr/bin/mytest";
    const slide_in: i64 = -4096;

    _ = std.c.unlink(path.ptr);
    try write(path, slide_in, bin_in, &pcs_in, &counts_in);

    var data = try read(alloc, io, path);
    defer data.deinit();

    try std.testing.expectEqual(slide_in, data.slide);
    try std.testing.expectEqualStrings(bin_in, data.bin_path);
    try std.testing.expectEqual(@as(usize, 3), data.pcs.len);
    try std.testing.expectEqual(pcs_in[0], data.pcs[0]);
    try std.testing.expectEqual(pcs_in[1], data.pcs[1]);
    try std.testing.expectEqual(pcs_in[2], data.pcs[2]);
}

test "zcov_format read rejects bad magic" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-badmagic.zcov");

    var hdr = Header{
        .magic = .{ 'B', 'A', 'D', '!' },
        .version = version,
        .slide = 0,
        .num_pcs = 0,
        .bin_path_len = 0,
    };
    const f = fopen(path.ptr, "wb") orelse return error.TestFailed;
    _ = fwrite(&hdr, @sizeOf(Header), 1, f);
    _ = fclose(f);

    try std.testing.expectError(error.InvalidMagic, read(alloc, io, path));
}

test "zcov_format read rejects unsupported version" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-badver.zcov");

    var hdr = Header{
        .magic = magic,
        .version = 999,
        .slide = 0,
        .num_pcs = 0,
        .bin_path_len = 0,
    };
    const f = fopen(path.ptr, "wb") orelse return error.TestFailed;
    _ = fwrite(&hdr, @sizeOf(Header), 1, f);
    _ = fclose(f);

    try std.testing.expectError(error.UnsupportedVersion, read(alloc, io, path));
}

test "zcov_format read returns EndOfStream on truncated file" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-truncated.zcov");

    // Write only 2 bytes — a full header requires @sizeOf(Header) bytes.
    const f = fopen(path.ptr, "wb") orelse return error.TestFailed;
    const short = [_]u8{ 'Z', 'C' };
    _ = fwrite(&short, 1, short.len, f);
    _ = fclose(f);

    try std.testing.expectError(error.EndOfStream, read(alloc, io, path));
}

test "zcov_format round-trip preserves per-block counts" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-counts.zcov");
    const pcs_in = [_]u64{ 0x10, 0x20, 0x30, 0x40 };
    // A zero count is a real miss and must survive the round trip.
    const counts_in = [_]u8{ 5, 0, 0, 255 };

    _ = std.c.unlink(path.ptr);
    try write(path, 0, "/bin/x", &pcs_in, &counts_in);
    var data = try read(alloc, io, path);
    defer data.deinit();

    try std.testing.expectEqualSlices(u8, &counts_in, data.counts);
    try std.testing.expectEqual(pcs_in.len, data.pcs.len);
}

test "zcov_format hitPcs returns only the blocks that executed" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-hitpcs.zcov");
    const pcs_in = [_]u64{ 0x10, 0x20, 0x30, 0x40 };
    const counts_in = [_]u8{ 1, 0, 9, 0 };

    _ = std.c.unlink(path.ptr);
    try write(path, 0, "/bin/x", &pcs_in, &counts_in);
    var data = try read(alloc, io, path);
    defer data.deinit();

    const hits = try data.hitPcs(alloc);
    defer alloc.free(hits);
    try std.testing.expectEqualSlices(u64, &.{ 0x10, 0x30 }, hits);
}

test "zcov_format write rejects mismatched pcs and counts" {
    const pcs = [_]u64{ 1, 2 };
    const counts = [_]u8{1};
    try std.testing.expectError(
        error.CountMismatch,
        write("/nonexistent/zcov-unit-mismatch.zcov", 0, "/bin/x", &pcs, &counts),
    );
}

test "zcov_format write refuses to follow a symlink and leaves its target alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const target_data = "do not overwrite me\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = target_data });
    try tmp.dir.symLink(io, "target", "coverage-1.zcov", .{});

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const link_path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/coverage-1.zcov", .{dir_path}, 0);

    const pcs = [_]u64{0x10};
    const counts = [_]u8{1};
    try std.testing.expectError(error.FileExists, write(link_path, 0, "/bin/x", &pcs, &counts));

    var buf: [64]u8 = undefined;
    const got = try tmp.dir.readFile(io, "target", &buf);
    try std.testing.expectEqualStrings(target_data, got);
}

test "zcov_format write refuses to replace an existing file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const old = "an earlier .zcov\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "coverage-1.zcov", .data = old });

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/coverage-1.zcov", .{dir_path}, 0);

    const pcs = [_]u64{0x10};
    const counts = [_]u8{1};
    try std.testing.expectError(error.FileExists, write(path, 0, "/bin/x", &pcs, &counts));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(old, try tmp.dir.readFile(io, "coverage-1.zcov", &buf));
}

test "zcov_format write removes the partial file when a write fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    // A file size limit of 0 makes the first write fail with EFBIG (SIGXFSZ ignored).
    const old_xfsz = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var saved_act: std.posix.Sigaction = undefined;
    std.posix.sigaction(.XFSZ, &old_xfsz, &saved_act);
    defer std.posix.sigaction(.XFSZ, &saved_act, null);
    const saved_lim = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = 0, .max = saved_lim.max });
    defer std.posix.setrlimit(.FSIZE, saved_lim) catch {};

    const pcs = [_]u64{0x10};
    const counts = [_]u8{1};
    try std.testing.expectError(error.WriteError, write(path, 0, "/bin/x", &pcs, &counts));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "coverage-1.zcov", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "coverage-1.zcov" ++ tmp_suffix, .{}));
}

test "zcov_format write replaces a leftover temp file and leaves none behind" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A partial file from a killed process that had the same PID.
    try tmp.dir.writeFile(io, .{ .sub_path = "coverage-1.zcov" ++ tmp_suffix, .data = "ZCO" });
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

    const pcs = [_]u64{ 0x10, 0x20 };
    const counts = [_]u8{ 1, 0 };
    try write(path, 0, "/bin/x", &pcs, &counts);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "coverage-1.zcov" ++ tmp_suffix, .{}));
    var data = try read(std.testing.allocator, io, path);
    defer data.deinit();
    try std.testing.expectEqualSlices(u64, &pcs, data.pcs);
}
