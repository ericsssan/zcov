//! Each case stops a forked child in a function of its own. `//@Y` marks a line
//! that must be reported as run, and `//@N` one that must not be: no process
//! gets there.
const std = @import("std");

var sink: u32 = 0;
var zero_value: u32 = 0;
const zero: *volatile u32 = &zero_value;

noinline fn act(n: u32) void {
    @as(*volatile u32, &sink).* +%= n;
}

extern "c" fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) usize;
extern "c" fn raise(sig: c_int) c_int;
extern "c" fn usleep(us: c_uint) c_int;

/// Runs `body` in a child and waits for it to end, however it does.
fn inChild(comptime case: fn () void) void {
    const pid = std.c.fork();
    if (pid == 0) {
        case();
        std.c._exit(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
}

noinline fn checkPanics() void {
    if (zero.* == 0) @panic("stop"); //@Y
    act(1); //@N
}
noinline fn panics() void {
    act(2); //@Y
    checkPanics(); //@Y
    act(3); //@N
}

noinline fn die() void {
    if (zero.* == 0) std.process.exit(0); //@Y
    act(4); //@N
}
noinline fn exits() void {
    die(); //@Y
    act(5); //@N
}

noinline fn terminate() void {
    if (zero.* == 0) _ = std.c.kill(std.c.getpid(), .TERM); //@Y
    act(6); //@N
}
noinline fn terminates() void {
    terminate(); //@Y
    act(7); //@N
}

fn onSignal(_: c_int) callconv(.c) void {
    std.process.exit(0); //@Y
}
noinline fn handles() void {
    _ = signal(@backingInt(std.posix.SIG.USR1), &onSignal); //@Y
    if (zero.* == 0) _ = raise(@backingInt(std.posix.SIG.USR1)); //@Y
    act(8); //@N
}

/// The compiler's `returnError` is left out of the stops, not this one.
noinline fn returnError() void {
    if (zero.* == 0) std.process.exit(0); //@Y
    act(9); //@N
}
noinline fn named() void {
    returnError(); //@Y
    act(10); //@N
}

var waiting: std.atomic.Value(bool) = .init(false);
noinline fn block() void {
    waiting.store(true, .release);
    while (zero.* == 0) _ = usleep(1000);
    act(11); //@N
}
fn worker() void {
    block();
    act(12); //@N
}
fn blocks() void {
    const thread = std.Thread.spawn(.{}, worker, .{}) catch return; //@Y
    thread.detach();
    while (!waiting.load(.acquire)) _ = usleep(100);
    std.process.exit(0);
}

/// An optimised build inlines this into both callers, which then add to the
/// same counters. Only the first runs it, and stops there, which leaves them as
/// if the other copy had run through.
fn body() void {
    act(13); //@Y
    die(); //@Y
    act(14); //@N
}
noinline fn stopsInside() void {
    body(); //@Y
    act(15); //@N
}
noinline fn neverReached() void {
    body();
    act(16); //@N
}
fn copies() void {
    stopsInside(); //@Y
    neverReached(); //@N
    act(17); //@N
}

/// Two functions of one name and no line in common: a stop in one says nothing
/// of the other. The one it is in is followed up to the stop, not marked whole.
const Stops = struct {
    noinline fn step() void {
        act(21); //@Y
        act(22); //@Y
        die(); //@Y
        act(23); //@N
    }
};
const GoesOn = struct {
    noinline fn step() void {
        act(24); //@Y
        act(25); //@Y
    }
};
fn namesakes() void {
    GoesOn.step(); //@Y
    Stops.step(); //@Y
}

/// A thread that has been joined is gone, if not at once.
fn joins() void {
    const thread = std.Thread.spawn(.{}, act, .{18}) catch return; //@Y
    thread.join(); //@Y
    act(19); //@Y
    std.process.exit(0); //@Y
}

test "stops" {
    inChild(panics); //@Y
    inChild(exits); //@Y
    inChild(terminates); //@Y
    inChild(handles); //@Y
    inChild(named); //@Y
    inChild(blocks); //@Y
    inChild(copies); //@Y
    inChild(joins); //@Y
    inChild(namesakes); //@Y
    act(20); //@Y
}
