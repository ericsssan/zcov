//! Binary format for .zcov coverage data files.
//!
//! Layout:
//!   Magic:      [4]u8  = "ZCOV"
//!   Version:    u32    = 3 (little-endian throughout)
//!   Slide:      i64    = ASLR slide: subtract from stored PCs to get virtual addrs
//!   NumPCs:     u32    = number of instrumented blocks
//!   BinPathLen: u16    = byte length of the binary path string
//!   BinPath:    [BinPathLen]u8
//!   PCs:        [NumPCs]u64 = runtime address of every instrumented block
//!   Counts:     [NumPCs]u8  = execution count per block, modulo 256: the
//!                             compiler's counters wrap, so a block that ran
//!                             a multiple of 256 times reads as 0
//!   Known:      u32    = 1 when the calls that had not returned are known
//!   NumStops:   u32
//!   Stops:      [NumStops]u64 = runtime addresses where those calls would have
//!                               gone on (see stops.zig)
//!
//! Version 2 ends after the counts, and says nothing of calls.
//!
//! PCs covers *every* instrumented block, not just the executed ones: a block
//! with count 0 is a real miss. Recording the whole table is what lets the
//! reporter tell "never ran" apart from "no code here", and its entries mark
//! block boundaries so an executed block can be expanded across its lines.

const std = @import("std");
const builtin = @import("builtin");

pub const magic: [4]u8 = "ZCOV".*;
pub const version: u32 = 3;
/// Still read.
const version_without_stops: u32 = 2;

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
/// place: `coverage-<pid>.zcov` is first written as
/// `coverage-<pid>.zcov.<unique>.tmp`, where `<unique>` is the monotonic clock
/// in hex (plus a retry count), so two writers with the same PID (containers in
/// different PID namespaces sharing one output directory) never share a
/// temporary file. The name does not end in `.zcov`, so directory scans that
/// collect `*.zcov` never pick up a file that is still being written, or one
/// left behind by a process that was killed mid-write (SIGKILL, or a writer
/// stuck past the fatal-signal deadline). Such a leftover is harmless: nothing
/// reads it and no writer ever touches another writer's temporary file. It can
/// be deleted at any time with `rm coverage-*.zcov.*.tmp`.
pub const tmp_suffix = ".tmp";

/// Suffix of the empty file the runtime leaves in place of a capture it could
/// not write (see `markLost` in sancov.zig).
pub const lost_suffix = ".lost";

/// Write a .zcov file to `path`. `pcs` are the runtime (slid) addresses of every
/// instrumented block and `counts` their execution counts, index for index.
/// `slide` is the ASLR slide for the current process.
/// `bin_path` is the absolute path to the test binary.
/// Note: path must be null-terminated (caller provides a buf with room for sentinel).
///
/// Uses only open(2), write(2), fsync(2), close(2), fstat(2)/fstatat(2)
/// (statx(2) on Linux), link(2), unlink(2), faccessat(2), clock_gettime(2) and
/// renameat2(2) / renamex_np(2), with no allocation and no stdio
/// buffering, so the runtime can call it from a signal handler.
///
/// The data goes to a temporary name unique to this writer (see `tmp_suffix`)
/// and is moved to `path` only once complete, so a partial file is never
/// visible under the final name. The file is fsync(2)ed before the move and
/// closed after it, and an fsync error fails the write, so a write-back error
/// (EIO, ENOSPC, EDQUOT, often reported only at fsync on NFS) never leaves a
/// truncated file published. Where fsync reports EINVAL, ENOTSUP/EOPNOTSUPP
/// or EROFS (not supported on that filesystem), or `skip_fsync` is set
/// (ZCOV_NO_FSYNC=1), the file is closed before the move instead and a close
/// error fails the write. The temporary file is created with O_EXCL and
/// a name already in use is never removed: the writer picks another name.
///
/// O_NOFOLLOW: if the temporary name is a symlink the write fails rather than
/// going wherever the link points.
///
/// Before the move, the file at the temporary name is checked (by device and
/// inode, without following symlinks) to be the one this writer opened; if it
/// was replaced, nothing is published. This narrows but does not close the
/// window between the check and link(2): someone with write access to the
/// directory could still swap the temporary name in between. The same holds
/// for the unlink in abort and the unlink of the temporary name after a
/// successful link. On Linux the check uses statx(2) and falls back to
/// the raw newfstatat(2) (fstatat64(2) on 32-bit x86 and arm) where statx fails
/// with ENOSYS or EPERM (kernels before 4.11, older container seccomp
/// profiles). That fallback exists only on the ABIs whose struct stat layout
/// was checked: x86_64, aarch64, riscv64, loongarch64, powerpc64, s390x, x86
/// and arm. Elsewhere (MIPS, SPARC, 32-bit RISC-V and others) a kernel without
/// a usable statx is unsupported: every write fails with error.WriteError and
/// nothing is published.
///
/// Never replaces: if anything already exists at `path` (another process's
/// .zcov, a planted file or symlink) the write fails with error.FileExists and
/// leaves it alone. The move is link(2), which fails rather than replace. On a
/// filesystem without hard links it falls back to a rename that refuses to
/// replace (renameat2(RENAME_NOREPLACE) on Linux, renamex_np(RENAME_EXCL) on
/// macOS). If neither operation can publish the file, the write fails and
/// removes its temporary file.
///
/// The early check for an existing `path` at the start is only an
/// optimisation and treats any error other than "exists" as absent (musl's
/// faccessat(AT_SYMLINK_NOFOLLOW) returns EINVAL on kernels before 5.8); link
/// and the no-replace rename are what decide.
pub fn write(
    path: [:0]const u8,
    slide: i64,
    bin_path: []const u8,
    pcs: []const u64,
    counts: []const u8,
    stops: ?[]const u64,
) WriteError!void {
    return writeImpl(path, slide, bin_path, pcs, counts, stops, null);
}

/// `write` for native addresses. On 32-bit targets each address is widened to
/// the format's u64 as it is written.
pub fn writeAddrs(
    path: [:0]const u8,
    slide: i64,
    bin_path: []const u8,
    pcs: []const usize,
    counts: []const u8,
    stops: ?[]const usize,
) WriteError!void {
    return writeImpl(path, slide, bin_path, pcs, counts, stops, null);
}

/// `writeAddrs` for stops that take a while to be known: the file is written
/// and moved into place saying they are not, and only then asks `later`, whose
/// answer is added to it. A process that ends in between leaves the former.
pub fn writeAddrsThen(
    path: [:0]const u8,
    slide: i64,
    bin_path: []const u8,
    pcs: []const usize,
    counts: []const u8,
    later: *const fn (usize) ?[]const usize,
    arg: usize,
) WriteError!void {
    return writeImpl(path, slide, bin_path, pcs, counts, @as(?[]const usize, null), .{ .ask = later, .arg = arg });
}

const Later = struct {
    ask: *const fn (usize) ?[]const usize,
    arg: usize,
};

fn writeImpl(
    path: [:0]const u8,
    slide: i64,
    bin_path: []const u8,
    pcs: anytype,
    counts: []const u8,
    stops: anytype,
    later: ?Later,
) WriteError!void {
    if (bin_path.len > std.math.maxInt(u16)) return error.BinPathTooLong;
    if (pcs.len != counts.len) return error.CountMismatch;

    // Refuse early, before writing anything, if the final name is taken.
    // Best effort only: on any error carry on, publish decides.
    if (existsNoFollow(path) catch false) return error.FileExists;

    var tmp = try TmpFile.create(path);
    errdefer tmp.abort();
    try tmp.writeBody(slide, bin_path, pcs, counts);
    try tmp.writeStops(stops);
    // Kept open past `commit`, to add to the same file whatever its name.
    const kept: std.c.fd_t = if (later != null) std.c.dup(tmp.fd) else -1;
    defer if (kept >= 0) {
        _ = std.c.close(kept);
    };
    try tmp.commit(path);
    if (kept >= 0) if (later.?.ask(later.?.arg)) |found| addStops(kept, found);
}

/// Adds `stops` to a file that ends in the head `writeStops` writes for none
/// known. The head is written last, so a file that is cut short, or that this
/// fails on, still says they are not known.
fn addStops(fd: std.c.fd_t, stops: []const usize) void {
    var head = [2]u32{ 1, @intCast(stops.len) };
    const end = std.c.lseek(fd, 0, std.c.SEEK.CUR);
    if (end < @sizeOf(@TypeOf(head))) return;
    TmpFile.writePcs(fd, stops) catch return;
    if (!skip_fsync) switch (fsyncFd(fd)) {
        .SUCCESS, .INVAL, .OPNOTSUPP, .ROFS => {},
        else => return,
    };
    _ = std.c.pwrite(fd, std.mem.asBytes(&head), @sizeOf(@TypeOf(head)), end - @sizeOf(@TypeOf(head)));
}

/// A temporary file owned by one writer, from creation to publication.
const TmpFile = struct {
    buf: [std.fs.max_path_bytes + 40]u8,
    len: usize,
    fd: std.c.fd_t,
    /// Device and inode of the file this writer created, taken from the fd
    /// right after open, so the name can still be checked once it is closed.
    id: ?FileId,
    /// Whether the temporary name still names this writer's file (false once
    /// it has been moved into place, or found to have been replaced).
    owns_name: bool,

    /// Names tried before giving up when every one is taken.
    const max_attempts = 64;

    fn name(self: *const TmpFile) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    fn create(path: [:0]const u8) WriteError!TmpFile {
        var self: TmpFile = undefined;
        // path ++ "." ++ up to 16 hex digits ++ "." ++ up to 2 hex digits ++ ".tmp" ++ NUL
        if (path.len + 1 + 16 + 1 + 2 + tmp_suffix.len + 1 > self.buf.len) return error.WriteError;
        const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
        const base = uniqueSeed();
        var attempt: u64 = 0;
        while (attempt < max_attempts) : (attempt += 1) {
            var n: usize = 0;
            @memcpy(self.buf[0..path.len], path);
            n = path.len;
            self.buf[n] = '.';
            n += 1;
            n += writeHex(self.buf[n..], base);
            self.buf[n] = '.';
            n += 1;
            n += writeHex(self.buf[n..], attempt);
            @memcpy(self.buf[n..][0..tmp_suffix.len], tmp_suffix);
            n += tmp_suffix.len;
            self.buf[n] = 0;
            self.len = n;
            const fd = std.c.open(self.name().ptr, flags, @as(c_uint, 0o644));
            if (fd >= 0) {
                self.fd = fd;
                self.id = fdId(fd);
                self.owns_name = true;
                return self;
            }
            // The name belongs to someone else (another writer, a leftover,
            // or a planted file): never remove it, try another name.
            if (std.posix.errno(fd) != .EXIST) return error.WriteError;
        }
        return error.WriteError;
    }

    fn writeBody(self: *TmpFile, slide: i64, bin_path: []const u8, pcs: anytype, counts: []const u8) WriteError!void {
        const hdr = Header{
            .magic = magic,
            .version = version,
            .slide = slide,
            .num_pcs = @intCast(pcs.len),
            .bin_path_len = @intCast(bin_path.len),
        };
        try writeAll(self.fd, std.mem.asBytes(&hdr));
        try writeAll(self.fd, bin_path);
        try writePcs(self.fd, pcs);
        try writeAll(self.fd, counts);
    }

    fn writeStops(self: *TmpFile, stops: anytype) WriteError!void {
        const head = [2]u32{ @intFromBool(stops != null), if (stops) |s| @intCast(s.len) else 0 };
        try writeAll(self.fd, std.mem.asBytes(&head));
        if (stops) |s| try writePcs(self.fd, s);
    }

    /// Write `pcs` (u64 or usize) as u64s. Narrower addresses are widened
    /// through a stack buffer, so this stays async-signal-safe.
    fn writePcs(fd: std.c.fd_t, pcs: anytype) WriteError!void {
        const Elem = std.meta.Elem(@TypeOf(pcs));
        if (@sizeOf(Elem) == 8) return writeAll(fd, std.mem.sliceAsBytes(pcs));
        var buf: [256]u64 = undefined;
        var i: usize = 0;
        while (i < pcs.len) {
            const n = @min(buf.len, pcs.len - i);
            for (buf[0..n], pcs[i..][0..n]) |*d, pc| d.* = pc;
            try writeAll(fd, std.mem.sliceAsBytes(buf[0..n]));
            i += n;
        }
    }

    /// Move the complete file to `path` without replacing anything there.
    fn commit(self: *TmpFile, path: [:0]const u8) WriteError!void {
        // Order: fsync, check the name, link, close. The fd stays open through
        // the dev/ino check and the link, so the inode cannot be freed and its
        // number reused (common on ext4 and tmpfs) by a file someone else puts
        // at the temporary name; with the fd closed first, such a file could
        // pass the check and be published. A write-back error (EIO, ENOSPC,
        // EDQUOT, reported at fsync on NFS) fails the write before anything
        // is published. Once fsync has succeeded the data is on stable
        // storage, so an error from the final close is ignored.
        //
        // Where fsync is skipped (ZCOV_NO_FSYNC=1) or the filesystem does not
        // support it (EINVAL, ENOTSUP/EOPNOTSUPP, EROFS), close is the only
        // place a write-back error can show up, so the fd is closed first and
        // a close error fails the write; the check then runs on a closed fd and
        // the inode-reuse window described above remains in that mode only.
        // All calls here are async-signal-safe. On failure abort() removes
        // the temporary name.
        const synced = if (skip_fsync) false else switch (fsyncFd(self.fd)) {
            .SUCCESS => true,
            .INVAL, .OPNOTSUPP, .ROFS => false,
            // ENOTSUP is its own value on macOS, the same as EOPNOTSUPP on Linux.
            else => |e| if (@hasField(std.posix.E, "NOTSUP") and e == @field(std.posix.E, "NOTSUP")) false else return error.WriteError,
        };
        if (!synced) {
            const fd = self.fd;
            self.fd = -1;
            if (closeFd(fd) != 0) return error.WriteError;
        }
        if (!self.nameIsOurs()) {
            // Someone replaced our temporary name; do not publish it, and do
            // not unlink what is there now.
            self.owns_name = false;
            return error.WriteError;
        }
        try publish(self.name(), path);
        self.owns_name = false;
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    /// Close the file and remove this writer's own temporary name, never one
    /// that now names another file. close and unlink are async-signal-safe.
    fn abort(self: *TmpFile) void {
        if (self.owns_name and self.nameIsOurs()) _ = std.c.unlink(self.name().ptr);
        self.owns_name = false;
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.fd = -1;
    }

    fn nameIsOurs(self: *const TmpFile) bool {
        const a = self.id orelse return false;
        const b = pathIdNoFollow(self.name()) orelse return false;
        return a.dev == b.dev and a.ino == b.ino;
    }
};

/// A seed for temporary names: CLOCK_MONOTONIC in nanoseconds. If the clock
/// cannot be read, a per-writer value instead (pid, thread id on Linux and a
/// process wide counter, never an address), so leftovers from earlier runs do
/// not all collide with the names this writer tries.
fn uniqueSeed() u64 {
    var ts: std.c.timespec = undefined;
    if (!(builtin.is_test and test_hooks.clock_fails) and
        std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) == 0)
        return @as(u64, @intCast(ts.sec)) *% std.time.ns_per_s +% @as(u64, @intCast(ts.nsec));
    return fallbackSeed();
}

var fallback_counter: u32 = 0;

fn fallbackSeed() u64 {
    const pid: u64 = @intCast(std.c.getpid());
    // Raw gettid on Linux. Elsewhere no thread id: std.Thread.getCurrentId()
    // caches the id in a threadlocal, which is not async-signal-safe in a
    // dlopen'd object and is stale in a forked child. The atomic counter
    // already gives each writer in the process its own value.
    const tid: u64 = if (builtin.os.tag == .linux)
        @as(u32, @bitCast(@as(i32, linux.gettid())))
    else
        0;
    const n: u64 = @atomicRmw(u32, &fallback_counter, .Add, 1, .monotonic);
    var x = (pid << 40) ^ (tid << 20) ^ n;
    // splitmix64 finaliser
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

/// Errors forced in tests to exercise the fallbacks.
const test_hooks = struct {
    var statx_errno: ?linux.E = null;
    var faccessat_errno: ?std.posix.E = null;
    var clock_fails: bool = false;
    var fsync_errno: ?std.posix.E = null;
    var close_fails: bool = false;
    var link_errno: ?std.posix.E = null;
    var rename_errno: ?std.posix.E = null;
};

/// Skip fsync before publishing and rely on the close error alone. Set once
/// at startup from ZCOV_NO_FSYNC=1 (see sancov.zig), never in a handler.
pub var skip_fsync: bool = false;

fn fsyncFd(fd: std.c.fd_t) std.posix.E {
    if (builtin.is_test) if (test_hooks.fsync_errno) |e| return e;
    if (std.c.fsync(fd) == 0) return .SUCCESS;
    return std.posix.errno(@as(c_int, -1));
}

fn closeFd(fd: std.c.fd_t) c_int {
    if (builtin.is_test and test_hooks.close_fails) {
        _ = std.c.close(fd);
        return -1;
    }
    return std.c.close(fd);
}

/// Lowercase hex of `v` into `out`, no leading zeros; returns the length.
fn writeHex(out: []u8, v: u64) usize {
    var tmp: [16]u8 = undefined;
    var x = v;
    var n: usize = 0;
    while (true) {
        tmp[n] = "0123456789abcdef"[@intCast(x & 0xf)];
        n += 1;
        x >>= 4;
        if (x == 0) break;
    }
    for (0..n) |i| out[i] = tmp[n - 1 - i];
    return n;
}

const FileId = struct { dev: u64, ino: u64 };
const linux = std.os.linux;

fn fdId(fd: std.c.fd_t) ?FileId {
    if (fd < 0) return null;
    return statId(fd, "", true).ok() catch null;
}

fn pathIdNoFollow(path: [:0]const u8) ?FileId {
    return statId(std.c.AT.FDCWD, path.ptr, false).ok() catch null;
}

/// Device and inode of `fd` (when `of_fd`) or of `path` relative to `dirfd`
/// without following a final symlink, or the errno on failure.
const StatResult = union(enum) {
    id: FileId,
    err: std.posix.E,
    fn ok(self: StatResult) error{Failed}!FileId {
        return switch (self) {
            .id => |id| id,
            .err => error.Failed,
        };
    }
};

fn statId(dirfd: std.c.fd_t, path: [*:0]const u8, of_fd: bool) StatResult {
    if (builtin.os.tag == .linux) {
        const flags: u32 = if (of_fd) linux.AT.EMPTY_PATH else linux.AT.SYMLINK_NOFOLLOW;
        var stx: linux.Statx = undefined;
        const e: linux.E = if (builtin.is_test and test_hooks.statx_errno != null)
            test_hooks.statx_errno.?
        else
            linux.errno(linux.statx(dirfd, path, flags, .{ .INO = true }, &stx));
        switch (e) {
            .SUCCESS => return .{ .id = .{ .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor, .ino = stx.ino } },
            // No statx (kernel before 4.11) or blocked by seccomp: use fstat.
            .NOSYS, .PERM => {},
            else => return .{ .err = @fromBackingInt(@intCast(@backingInt(e))) },
        }
        return newfstatatId(dirfd, if (of_fd) "" else path, flags);
    }
    var st: std.c.Stat = undefined;
    const rc = if (of_fd) std.c.fstat(dirfd, &st) else std.c.fstatat(dirfd, path, &st, std.c.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) return .{ .err = std.posix.errno(rc) };
    return .{ .id = .{ .dev = @bitCast(@as(i64, @intCast(st.dev))), .ino = @intCast(st.ino) } };
}

/// The pre-statx fallback on Linux, async-signal-safe, on the ABIs whose kernel
/// struct stat layout was checked:
///  - newfstatat(2) (fstatat on the generic syscall table) on x86_64, aarch64,
///    riscv64, loongarch64, powerpc64 and s390x, where struct stat starts with
///    st_dev and st_ino as two 64-bit words;
///  - fstatat64(2) on 32-bit x86 and arm, where struct stat64 starts with a
///    64-bit st_dev and ends with the 64-bit st_ino (at byte 88 of 96 on x86,
///    96 of 104 on arm, which aligns 64-bit fields to 8).
/// Every other ABI (MIPS n64, whose st_dev is 32 bits plus padding; SPARC;
/// 32-bit RISC-V, MIPS and PowerPC) returns ENOSYS: there a kernel without a
/// usable statx is unsupported and writes fail.
fn newfstatatId(dirfd: std.c.fd_t, path: [*:0]const u8, flags: u32) StatResult {
    const Layout = struct { nr: linux.SYS, ino_off: usize };
    const arch = builtin.cpu.arch;
    // Zig versions differ in the name of big-endian aarch64.
    const layout: Layout = comptime switch (if (arch.family() == .aarch64) .aarch64 else arch) {
        .x86_64, .aarch64, .riscv64, .loongarch64, .powerpc64, .powerpc64le, .s390x => .{
            .nr = if (@hasField(linux.SYS, "newfstatat")) linux.SYS.newfstatat else linux.SYS.fstatat,
            .ino_off = 8,
        },
        .x86 => .{ .nr = linux.SYS.fstatat64, .ino_off = 88 },
        .arm, .armeb, .thumb, .thumbeb => .{ .nr = linux.SYS.fstatat64, .ino_off = 96 },
        else => return .{ .err = .NOSYS },
    };
    // Larger than struct stat / stat64 on every ABI above (at most 144 bytes).
    var buf: [256]u8 align(8) = undefined;
    const rc = linux.syscall4(layout.nr, @bitCast(@as(isize, dirfd)), @intFromPtr(path), @intFromPtr(&buf), flags);
    const e = linux.errno(rc);
    if (e != .SUCCESS) return .{ .err = @fromBackingInt(@intCast(@backingInt(e))) };
    // Same dev encoding as the statx path: major << 32 | minor.
    const d = std.mem.readInt(u64, buf[0..8], builtin.cpu.arch.endian());
    const ino = std.mem.readInt(u64, buf[layout.ino_off..][0..8], builtin.cpu.arch.endian());
    const major = ((d >> 8) & 0xfff) | ((d >> 32) & ~@as(u64, 0xfff));
    const minor = (d & 0xff) | ((d >> 12) & ~@as(u64, 0xff));
    return .{ .id = .{ .dev = (major << 32) | (minor & 0xffffffff), .ino = ino } };
}

extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
extern "c" fn renamex_np(old: [*:0]const u8, new: [*:0]const u8, flags: c_uint) c_int;
extern "c" fn faccessat(dirfd: std.c.fd_t, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;
const darwin_rename_excl: c_uint = 0x00000004;

/// Whether anything (including a dangling symlink) exists at `path`, via
/// faccessat(AT_SYMLINK_NOFOLLOW). Only ENOENT counts as absent; any other
/// failure is an error. Used only for the early best-effort check.
fn existsNoFollow(path: [:0]const u8) WriteError!bool {
    const e: std.posix.E = if (builtin.is_test and test_hooks.faccessat_errno != null)
        test_hooks.faccessat_errno.?
    else if (faccessat(std.c.AT.FDCWD, path.ptr, std.c.F_OK, std.c.AT.SYMLINK_NOFOLLOW) == 0)
        .SUCCESS
    else
        std.posix.errno(-1);
    return switch (e) {
        .SUCCESS => true,
        .NOENT => false,
        else => error.WriteError,
    };
}

/// ENOTSUP and EOPNOTSUPP are distinct on macOS and equal on Linux.
fn isNotSupported(e: std.posix.E) bool {
    if (e == .OPNOTSUPP) return true;
    if (@hasField(std.posix.E, "NOTSUP")) return e == @field(std.posix.E, "NOTSUP");
    return false;
}

/// Move the complete temporary file to its final name without replacing
/// anything there. The caller removes `tmp_path` on failure.
fn publish(tmp_path: [:0]const u8, path: [:0]const u8) WriteError!void {
    const link_err: std.posix.E = if (builtin.is_test and test_hooks.link_errno != null)
        test_hooks.link_errno.?
    else if (std.c.link(tmp_path.ptr, path.ptr) == 0)
        .SUCCESS
    else
        std.posix.errno(-1);
    switch (link_err) {
        .SUCCESS => {
            _ = std.c.unlink(tmp_path.ptr);
            return;
        },
        .EXIST => return error.FileExists,
        // No hard links on this filesystem (FAT, some network shares).
        .PERM, .NOSYS, .MLINK => {},
        else => if (!isNotSupported(link_err)) return error.WriteError,
    }
    switch (renameNoReplace(tmp_path, path)) {
        .SUCCESS => return,
        .EXIST => return error.FileExists,
        else => return error.WriteError,
    }
}

/// rename(2) that fails with EEXIST rather than replace; ENOSYS where the
/// platform has no such call.
fn renameNoReplace(old: [:0]const u8, new: [:0]const u8) std.posix.E {
    if (builtin.is_test) if (test_hooks.rename_errno) |e| return e;
    switch (builtin.os.tag) {
        .linux => {
            const rc = linux.renameat2(linux.AT.FDCWD, old.ptr, linux.AT.FDCWD, new.ptr, .{ .NOREPLACE = true });
            return @fromBackingInt(@intCast(@backingInt(linux.errno(rc))));
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            if (renamex_np(old.ptr, new.ptr, darwin_rename_excl) == 0) return .SUCCESS;
            return std.posix.errno(-1);
        },
        else => return .NOSYS,
    }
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
    /// Runtime addresses where the calls that had not returned would have gone
    /// on, or null when that is not known.
    stops: ?[]u64 = null,
    version: u32 = version,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ZcovData) void {
        self.allocator.free(self.bin_path);
        self.allocator.free(self.pcs);
        self.allocator.free(self.counts);
        if (self.stops) |s| self.allocator.free(s);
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
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var fr = file.reader(io, &.{});

    var hdr: Header = undefined;
    fr.interface.readSliceAll(std.mem.asBytes(&hdr)) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        else => |e| return e,
    };

    if (!std.mem.eql(u8, &hdr.magic, &magic)) return error.InvalidMagic;
    if (hdr.version != version and hdr.version != version_without_stops) return error.UnsupportedVersion;

    // A damaged count must not make us allocate for more than the file holds.
    const size = file.length(io) catch |err| switch (err) {
        error.Streaming => return error.ReadFailed,
        else => |e| return e,
    };
    var left = size -| (@sizeOf(Header) + @as(u64, hdr.bin_path_len));
    if (@as(u64, hdr.num_pcs) * (@sizeOf(u64) + 1) > left) return error.EndOfStream;
    left -= @as(u64, hdr.num_pcs) * (@sizeOf(u64) + 1);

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

    var stops: ?[]u64 = null;
    errdefer if (stops) |s| allocator.free(s);
    if (hdr.version == version) {
        var head: [2]u32 = undefined;
        fr.interface.readSliceAll(std.mem.asBytes(&head)) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => |e| return e,
        };
        if (@as(u64, head[1]) * @sizeOf(u64) > left -| @sizeOf(@TypeOf(head))) return error.EndOfStream;
        if (head[0] == 1) {
            stops = try allocator.alloc(u64, head[1]);
            fr.interface.readSliceAll(std.mem.sliceAsBytes(stops.?)) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => |e| return e,
            };
        }
    }

    return ZcovData{
        .stops = stops,
        .version = hdr.version,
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
    try write(path, -256, bin, &pcs, &counts, null);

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
    try write(path, 0, "/bin/empty", &.{}, &.{}, null);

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
        write("/nonexistent/zcov-unit-toolong.zcov", 0, too_long, &.{}, &.{}, null),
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
    try write(path, slide_in, bin_in, &pcs_in, &counts_in, null);

    var data = try read(alloc, io, path);
    defer data.deinit();

    try std.testing.expectEqual(slide_in, data.slide);
    try std.testing.expectEqualStrings(bin_in, data.bin_path);
    try std.testing.expectEqual(@as(usize, 3), data.pcs.len);
    try std.testing.expectEqual(pcs_in[0], data.pcs[0]);
    try std.testing.expectEqual(pcs_in[1], data.pcs[1]);
    try std.testing.expectEqual(pcs_in[2], data.pcs[2]);
}

test "zcov_format keeps where calls stopped, and reads a capture that does not say" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-stops.zcov");

    for ([_]?[]const u64{ &.{ 0x1234, 0x10 }, &.{}, null }) |stops| {
        _ = std.c.unlink(path.ptr);
        try write(path, 0, "/bin/x", &.{0x1000}, &.{1}, stops);
        var data = try read(alloc, io, path);
        defer data.deinit();
        try std.testing.expectEqual(version, data.version);
        if (stops) |want| try std.testing.expectEqualSlices(u64, want, data.stops.?) else try std.testing.expectEqual(null, data.stops);
    }

    // The format before this one ends after the counts.
    const hdr: Header = .{ .magic = magic, .version = version_without_stops, .slide = 0, .num_pcs = 1, .bin_path_len = 1 };
    _ = std.c.unlink(path.ptr);
    const f = fopen(path.ptr, "wb") orelse return error.TestFailed;
    _ = fwrite(&hdr, @sizeOf(Header), 1, f);
    _ = fwrite("x", 1, 1, f);
    _ = fwrite(&[_]u64{0x1000}, 8, 1, f);
    _ = fwrite(&[_]u8{1}, 1, 1, f);
    _ = fclose(f);
    var data = try read(alloc, io, path);
    defer data.deinit();
    try std.testing.expectEqual(version_without_stops, data.version);
    try std.testing.expectEqual(null, data.stops);
    try std.testing.expectEqual(1, data.counts[0]);
}

test "zcov_format a count larger than the file is refused before it is allocated" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-counts.zcov");
    // An allocator that gives nothing: to ask it for anything is the failure.
    var none: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });

    const Damage = struct { num_pcs: u32, num_stops: u32 };
    for ([_]Damage{ .{ .num_pcs = std.math.maxInt(u32), .num_stops = 0 }, .{ .num_pcs = 0, .num_stops = std.math.maxInt(u32) } }) |d| {
        const hdr: Header = .{ .magic = magic, .version = version, .slide = 0, .num_pcs = d.num_pcs, .bin_path_len = 0 };
        _ = std.c.unlink(path.ptr);
        const f = fopen(path.ptr, "wb") orelse return error.TestFailed;
        _ = fwrite(&hdr, @sizeOf(Header), 1, f);
        _ = fwrite(&[_]u32{ 1, d.num_stops }, 8, 1, f);
        _ = fclose(f);
        none.alloc_index = 0;
        none.fail_index = 0;
        try std.testing.expectError(error.EndOfStream, read(none.allocator(), io, path));
    }
}

test "zcov_format writePcs widens narrow addresses across buffer chunks" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "zcov-unit-narrow.zcov");
    // More than one 256-entry chunk, with high bits set, as on 32-bit targets.
    var pcs_in: [600]u32 = undefined;
    for (&pcs_in, 0..) |*pc, k| pc.* = 0xF000_0000 | @as(u32, @intCast(k));
    var counts_in: [600]u8 = undefined;
    @memset(&counts_in, 1);

    _ = std.c.unlink(path.ptr);
    try writeImpl(path, 0, "/bin/t", @as([]const u32, &pcs_in), &counts_in, @as(?[]const u64, null), null);

    var data = try read(alloc, io, path);
    defer data.deinit();
    try std.testing.expectEqual(@as(usize, 600), data.pcs.len);
    for (pcs_in, data.pcs) |want, got| try std.testing.expectEqual(@as(u64, want), got);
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
    try write(path, 0, "/bin/x", &pcs_in, &counts_in, null);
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
    try write(path, 0, "/bin/x", &pcs_in, &counts_in, null);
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
        write("/nonexistent/zcov-unit-mismatch.zcov", 0, "/bin/x", &pcs, &counts, null),
    );
}

var then_path: [:0]const u8 = "";
var then_known_before: ?bool = null;
fn thenStops(arg: usize) ?[]const usize {
    var data = read(std.testing.allocator, std.testing.io, then_path) catch return null;
    defer data.deinit();
    then_known_before = data.stops != null;
    const found = [_]usize{ 0x40, 0x80 };
    return if (arg == 1) &found else null;
}

test "zcov_format stops that come late are added to a file already in place" {
    const path = "/tmp/zcov-test-late-stops.zcov";
    then_path = path;
    for ([_]usize{ 1, 0 }) |answers| {
        _ = std.c.unlink(path);
        defer _ = std.c.unlink(path);
        then_known_before = null;
        try writeAddrsThen(path, 0, "/bin/x", &.{0x10}, &.{1}, &thenStops, answers);
        // It was there, and whole, when asked.
        try std.testing.expectEqual(false, then_known_before);
        var data = try read(std.testing.allocator, std.testing.io, path);
        defer data.deinit();
        if (answers == 1) {
            try std.testing.expectEqualSlices(u64, &.{ 0x40, 0x80 }, data.stops.?);
        } else try std.testing.expectEqual(null, data.stops);
    }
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
    try std.testing.expectError(error.FileExists, write(link_path, 0, "/bin/x", &pcs, &counts, null));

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
    try std.testing.expectError(error.FileExists, write(path, 0, "/bin/x", &pcs, &counts, null));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(old, try tmp.dir.readFile(io, "coverage-1.zcov", &buf));
}

/// How many temporary files (`*.tmp`) are in `tmp`.
fn countTmpFiles(tmp: *std.testing.TmpDir) !usize {
    const io = std.testing.io;
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, tmp_suffix)) n += 1;
    }
    return n;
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
    try std.testing.expectError(error.WriteError, write(path, 0, "/bin/x", &pcs, &counts, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "coverage-1.zcov", .{}));
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format write leaves another writer's temp file alone and leaves none of its own" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A partial file from a killed process that had the same PID.
    try tmp.dir.writeFile(io, .{ .sub_path = "coverage-1.zcov.0.0" ++ tmp_suffix, .data = "ZCO" });
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

    const pcs = [_]u64{ 0x10, 0x20 };
    const counts = [_]u8{ 1, 0 };
    try write(path, 0, "/bin/x", &pcs, &counts, null);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ZCO", try tmp.dir.readFile(io, "coverage-1.zcov.0.0" ++ tmp_suffix, &buf));
    try std.testing.expectEqual(@as(usize, 1), try countTmpFiles(&tmp));
    var data = try read(std.testing.allocator, io, path);
    defer data.deinit();
    try std.testing.expectEqualSlices(u64, &pcs, data.pcs);
}

test "zcov_format two writers with the same pid: the first complete file wins, the other gets FileExists" {
    const io = std.testing.io;
    // Both orders: the writer that started first commits first, and last.
    for ([_]bool{ false, true }) |second_commits_first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

        const pcs_a = [_]u64{ 0xa0, 0xa8 };
        const pcs_b = [_]u64{ 0xb0, 0xb8, 0xc0 };
        var a = try TmpFile.create(path);
        defer a.abort();
        var b = try TmpFile.create(path);
        defer b.abort();
        try std.testing.expect(!std.mem.eql(u8, a.name(), b.name()));
        // Neither creation removed the other's file.
        try std.testing.expect(a.nameIsOurs());
        try std.testing.expect(b.nameIsOurs());
        try a.writeBody(1, "/bin/a", &pcs_a, &[_]u8{ 1, 1 });
        try b.writeBody(2, "/bin/b", &pcs_b, &[_]u8{ 1, 1, 1 });
        for ([_]*TmpFile{ &a, &b }) |t| try t.writeStops(@as(?[]const u64, null));

        const first = if (second_commits_first) &b else &a;
        const second = if (second_commits_first) &a else &b;
        try first.commit(path);
        try std.testing.expectError(error.FileExists, second.commit(path));
        second.abort();

        var data = try read(std.testing.allocator, io, path);
        defer data.deinit();
        try std.testing.expectEqualSlices(u64, if (second_commits_first) &pcs_b else &pcs_a, data.pcs);
        try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
    }
}

test "zcov_format a writer killed mid-write is never published" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

    // Writer A (same PID, other namespace) gets as far as a partial header
    // and is killed: its file is closed and never committed.
    var a = try TmpFile.create(path);
    try writeAll(a.fd, "ZCOV");
    _ = std.c.close(a.fd);

    // Writer B then writes its whole file and publishes it.
    const pcs = [_]u64{ 0x10, 0x20 };
    try write(path, 0, "/bin/b", &pcs, &[_]u8{ 1, 0 }, null);
    var data = try read(std.testing.allocator, io, path);
    defer data.deinit();
    try std.testing.expectEqualSlices(u64, &pcs, data.pcs);
    // A's partial file is still there, untouched, under its own name only.
    try std.testing.expectEqual(@as(usize, 1), try countTmpFiles(&tmp));
    try std.testing.expect(pathIdNoFollow(a.name()) != null);
}

test "zcov_format commit refuses to publish a temp file that was replaced" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

    var a = try TmpFile.create(path);
    defer a.abort();
    try a.writeBody(0, "/bin/a", &[_]u64{0x10}, &[_]u8{1});
    // Another file takes over A's temporary name.
    var other_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const other = try tmpPath(&tmp, &other_buf, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "not ours" });
    try std.testing.expectEqual(@as(c_int, 0), rename(other.ptr, a.name().ptr));

    try std.testing.expectError(error.WriteError, a.commit(path));
    a.abort();
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "coverage-1.zcov", .{}));
    // The replacement was not unlinked by the failed writer.
    try std.testing.expect(pathIdNoFollow(a.name()) != null);
}

test "zcov_format renameNoReplace refuses to replace" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "x", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "y", .data = "y" });
    var xb: [std.fs.max_path_bytes + 1]u8 = undefined;
    var yb: [std.fs.max_path_bytes + 1]u8 = undefined;
    const x = try tmpPath(&tmp, &xb, "x");
    const y = try tmpPath(&tmp, &yb, "y");
    const e = renameNoReplace(x, y);
    if (e != .NOSYS and e != .INVAL and !isNotSupported(e)) try std.testing.expectEqual(std.posix.E.EXIST, e);
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("y", try tmp.dir.readFile(io, "y", &buf));
}

test "zcov_format write works when statx is unavailable (ENOSYS/EPERM) and faccessat fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    defer test_hooks.statx_errno = null;
    defer test_hooks.faccessat_errno = null;
    for ([_]linux.E{ .NOSYS, .PERM }) |se| {
        for ([_]?std.posix.E{ null, .INVAL, .PERM }) |fe| {
            test_hooks.statx_errno = se;
            test_hooks.faccessat_errno = fe;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
            const pcs = [_]u64{ 0x10, 0x20 };
            try write(path, 0, "/bin/x", &pcs, &[_]u8{ 1, 0 }, null);
            // link refuses to replace even though the early check could not run.
            try std.testing.expectError(error.FileExists, write(path, 0, "/bin/y", &pcs, &[_]u8{ 0, 0 }, null));
            try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
            // The fstatat fallback still sees through to the right answer.
            try std.testing.expect(pathIdNoFollow(path) != null);
            var data = try read(std.testing.allocator, io, path);
            defer data.deinit();
            try std.testing.expectEqualStrings("/bin/x", data.bin_path);
        }
    }
    // The fallback reports the same device and inode as statx.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "f");
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    test_hooks.statx_errno = null;
    const via_statx = pathIdNoFollow(path).?;
    test_hooks.statx_errno = .NOSYS;
    const via_fstatat = pathIdNoFollow(path).?;
    try std.testing.expectEqual(via_statx, via_fstatat);
}

test "zcov_format removes its temporary file when exclusive publication is unavailable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");

    test_hooks.link_errno = .OPNOTSUPP;
    defer test_hooks.link_errno = null;
    test_hooks.rename_errno = .NOSYS;
    defer test_hooks.rename_errno = null;

    try std.testing.expectError(error.WriteError, write(path, 0, "/bin/x", &.{0x10}, &.{1}, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "coverage-1.zcov", .{}));
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format names stay per-writer when the clock cannot be read" {
    defer test_hooks.clock_fails = false;
    test_hooks.clock_fails = true;
    try std.testing.expect(uniqueSeed() != 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    try write(path, 0, "/bin/x", &[_]u64{0x10}, &[_]u8{1}, null);
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format fallbackSeed takes no address and differs per call" {
    // No parameters: nothing like a stack address can reach the name.
    try std.testing.expectEqual(0, @typeInfo(@TypeOf(fallbackSeed)).@"fn".param_types.len);
    const a = fallbackSeed();
    const b = fallbackSeed();
    try std.testing.expect(a != b);
}

test "zcov_format EINVAL from fsync is treated as unsupported and still publishes" {
    defer test_hooks.fsync_errno = null;
    test_hooks.fsync_errno = .INVAL;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    try write(path, 0, "/bin/x", &[_]u64{0x10}, &[_]u8{1}, null);
    try std.testing.expect(pathIdNoFollow(path) != null);
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format skip_fsync never calls fsync and still publishes" {
    // An fsync that would fail with EIO is not reached when skipped.
    defer test_hooks.fsync_errno = null;
    defer skip_fsync = false;
    test_hooks.fsync_errno = .IO;
    skip_fsync = true;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    try write(path, 0, "/bin/x", &[_]u64{0x10}, &[_]u8{1}, null);
    try std.testing.expect(pathIdNoFollow(path) != null);
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format a close error without fsync publishes nothing and leaves no temp file" {
    defer test_hooks.close_fails = false;
    defer skip_fsync = false;
    test_hooks.close_fails = true;
    skip_fsync = true;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    try std.testing.expectError(error.WriteError, write(path, 0, "/bin/x", &[_]u64{0x10}, &[_]u8{1}, null));
    try std.testing.expect(pathIdNoFollow(path) == null);
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}

test "zcov_format an fsync failure publishes nothing and leaves no temp file" {
    defer test_hooks.fsync_errno = null;
    test_hooks.fsync_errno = .IO;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf, "coverage-1.zcov");
    try std.testing.expectError(error.WriteError, write(path, 0, "/bin/x", &[_]u64{0x10}, &[_]u8{1}, null));
    try std.testing.expect(pathIdNoFollow(path) == null);
    try std.testing.expectEqual(@as(usize, 0), try countTmpFiles(&tmp));
}
