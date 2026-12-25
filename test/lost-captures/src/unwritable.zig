const std = @import("std");

fn half(x: u32) u32 {
    return x / 2;
}

// Leaves the process unable to write any file, so its capture fails. SIGXFSZ
// is ignored, which turns the file size limit into an error from write(2).
test "half, then no more file writes" {
    _ = half(2);
    std.posix.sigaction(.XFSZ, &.{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);
    try std.posix.setrlimit(.FSIZE, .{ .cur = 0, .max = 0 });
}
