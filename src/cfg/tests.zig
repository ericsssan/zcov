//! Test root for the control-flow analysis: `zig build test` runs every test
//! in the files referenced here.

test {
    _ = @import("flow.zig");
    _ = @import("binary.zig");
    _ = @import("aarch64.zig");
    _ = @import("x86_64.zig");
    _ = @import("counters.zig");
}
