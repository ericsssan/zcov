//! What a run is known to be missing, or could not check.
//!
//! Anything that keeps code out of the figures is added to one list here.
//! `--fail-under` is met only by a run with nothing in it, and `--status-file`
//! writes it out for a caller that wants to know without reading the log.

const std = @import("std");

/// The `version` of the status file. Change it when a field changes meaning or
/// goes away; a new kind of gap does not.
pub const status_version = 1;

pub const Class = enum {
    /// Code that should be in the figures is not.
    lost,
    /// zig-cov could not find out whether any is.
    unchecked,
};

pub const Kind = enum {
    /// A .zcov file that could not be read or resolved.
    unreadable_capture,
    /// A .zcov file that does not match the binary or sources on disk.
    stale_capture,
    /// A test process that could not write its .zcov.
    unwritten_capture,
    /// A .zcov written into the project instead of zig-cov's directory.
    stray_capture,
    /// A line table that could not be read.
    unreadable_line_table,
    /// A test compile for another target, left unmeasured.
    foreign_target,
    /// No coverage data to report.
    no_coverage,
    /// A source file that cannot be read or does not parse, so what depends on it is not known.
    unchecked_source,
    /// Tests for another target were not looked for.
    targets_unchecked,
    /// The project directory could not be searched for stray captures.
    strays_unchecked,
    /// `report` sees only the files it is given.
    completeness_unknown,

    pub fn class(kind: Kind) Class {
        return switch (kind) {
            .unreadable_capture,
            .stale_capture,
            .unwritten_capture,
            .stray_capture,
            .unreadable_line_table,
            .foreign_target,
            .no_coverage,
            => .lost,
            .unchecked_source,
            .targets_unchecked,
            .strays_unchecked,
            .completeness_unknown,
            => .unchecked,
        };
    }
};

pub const Gap = struct {
    kind: Kind,
    class: Class,
    /// Which file, process or test compile, for a person to read.
    detail: []const u8,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Gap) = .empty,

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(list: *List) void {
        list.arena.deinit();
        list.* = undefined;
    }

    pub fn add(list: *List, kind: Kind, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        const arena = list.arena.allocator();
        const detail = try std.fmt.allocPrint(arena, fmt, args);
        try list.items.append(arena, .{ .kind = kind, .class = kind.class(), .detail = detail });
    }

    /// How many gaps keep `--fail-under` from being met. `report` cannot know
    /// that its files are all of them, and a threshold on it still holds for
    /// the files given.
    pub fn failing(list: *const List) usize {
        var n: usize = 0;
        for (list.items.items) |gap| {
            if (gap.kind != .completeness_unknown) n += 1;
        }
        return n;
    }
};

/// The status file's content. `tests_exit_code` is null when zig-cov ran no
/// tests (`report`).
pub fn writeStatus(w: *std.Io.Writer, list: *const List, tests_exit_code: ?u8) std.Io.Writer.Error!void {
    try std.json.Stringify.value(.{
        .version = status_version,
        .complete = list.items.items.len == 0 and (tests_exit_code orelse 0) == 0,
        .tests_exit_code = tests_exit_code,
        .gaps = list.items.items,
    }, .{}, w);
    try w.writeByte('\n');
}

test "only an empty list with passing tests is complete" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    var buf: [512]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try writeStatus(&w, &list, 0);
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"complete\":true,\"tests_exit_code\":0,\"gaps\":[]}\n",
        w.buffered(),
    );

    w = .fixed(&buf);
    try writeStatus(&w, &list, 1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"complete\":false") != null);

    try list.add(.foreign_target, "{s}", .{"test (riscv64-linux-musl)"});
    w = .fixed(&buf);
    try writeStatus(&w, &list, 0);
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"complete\":false,\"tests_exit_code\":0,\"gaps\":[{\"kind\":\"foreign_target\"," ++
            "\"class\":\"lost\",\"detail\":\"test (riscv64-linux-musl)\"}]}\n",
        w.buffered(),
    );
}

test "a source that does not parse is not lost coverage, and fails a threshold" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    try list.add(.unchecked_source, "a.zig", .{});
    try std.testing.expectEqual(Class.unchecked, list.items.items[0].class);
    try std.testing.expectEqual(@as(usize, 1), list.failing());
}

test "not knowing whether report has every capture does not fail a threshold" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    try list.add(.completeness_unknown, "report", .{});
    try std.testing.expectEqual(@as(usize, 0), list.failing());
    try list.add(.unreadable_capture, "a.zcov", .{});
    try std.testing.expectEqual(@as(usize, 1), list.failing());
}
