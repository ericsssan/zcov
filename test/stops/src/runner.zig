//! A runner with one call of each test, so that an optimised build inlines a
//! lone test into it, where there are no counters.
const std = @import("std");
const builtin = @import("builtin");
const Slice = std.Build.abi.fuzz.Slice;

pub fn main() void {
    for (builtin.test_functions) |t| t.func() catch {};
}

// What Zig's fuzzer library expects of a runner. Never called here.
export fn runner_test_run(_: u32) void {}
export fn runner_test_name(_: u32) Slice {
    return .fromSlice("");
}
export fn runner_broadcast_input(_: u32, _: Slice) void {}
export fn runner_start_input_poller() void {}
export fn runner_stop_input_poller() void {}
export fn runner_futex_wait(_: *const u32, _: u32) bool {
    return false;
}
export fn runner_futex_wake(_: *const u32, _: u32) void {}
