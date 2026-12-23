const std = @import("std");
const expect = @import("shakedown").expect;
const sweep = @import("../glob.zig");
const walking = @import("../walk.zig");
const ignore = @import("../ignore.zig");
const shakedown = @import("shakedown");
const gpa = std.testing.allocator;

fn tree(io: std.Io, dir: std.Io.Dir) !void {
    for ([_][]const u8{ "src/lib", "src/.hidden", "other/deep" }) |path| try dir.createDirPath(io, path);
    for ([_][]const u8{ "src/a.c", "src/lib/b.h", "src/.hidden/c.c", "src/a.txt", "other/deep/d.c", "src/lib.c" }) |path| try dir.writeFile(io, .{ .sub_path = path, .data = "" });
}

fn pathsEqual(paths: *const walking.Paths, want: []const []const u8) !void {
    try expect.equal(want.len, paths.items().len);
    for (paths.items(), want) |entry, name| try std.testing.expectEqualStrings(name, entry.path);
}

test "complete Walk expansion starts at base, prunes, and sorts globally" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var p: sweep.Pattern = try .compile(gpa, "src/**/*.{c,h}", .{ .syntax = .glob });
    defer p.deinit();
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .hidden = false, .files_only = true, .order = .lexical });
    defer paths.deinit();
    try pathsEqual(&paths, &.{ "src/a.c", "src/lib.c", "src/lib/b.h" });
    var b: sweep.Set.Builder = .init(gpa);
    defer b.deinit();
    _ = try b.add("src/**/*.h", .{});
    _ = try b.add("other/**/*.c", .{});
    var set = try b.build();
    defer set.deinit();
    var cache: sweep.Set.Cache = try .init(gpa, &set, .{});
    defer cache.deinit();
    var many = try walking.expand(gpa, io, tmp.dir, .{ .set = .{ .set = &set, .cache = &cache } }, .{ .order = .lexical });
    defer many.deinit();
    try pathsEqual(&many, &.{ "other/deep/d.c", "src/lib/b.h" });
}

test "complete Walk finds a composed pattern's directory by its stored spelling" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cafe\u{301}/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "cafe\u{301}/lib/a.c", .data = "" });
    for ([_][]const u8{ "caf\u{e9}/lib/*.c", "cafe\u{301}/lib/*.c" }) |text| {
        var p: sweep.Pattern = try .compile(gpa, text, .{ .normalization = .nfc });
        defer p.deinit();
        var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{});
        defer paths.deinit();
        try pathsEqual(&paths, &.{"cafe\u{301}/lib/a.c"});
    }
}

test "complete Walk takes `.` and `..` in a base for directories, not entries" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const src = try tmp.dir.openDir(io, "src", .{});
    defer src.close(io);
    const Case = struct { dir: std.Io.Dir, text: []const u8, want: []const []const u8 };
    for ([_]Case{
        .{ .dir = tmp.dir, .text = "./src/*.c", .want = &.{ "./src/a.c", "./src/lib.c" } },
        .{ .dir = tmp.dir, .text = "src/./*.c", .want = &.{ "src/./a.c", "src/./lib.c" } },
        .{ .dir = src, .text = "../other/deep/*.c", .want = &.{"../other/deep/d.c"} },
        .{ .dir = src, .text = "../src/lib/*.h", .want = &.{"../src/lib/b.h"} },
    }) |case| {
        var p: sweep.Pattern = try .compile(gpa, case.text, .{});
        defer p.deinit();
        var stack: ignore.Stack = .init(gpa, .{});
        defer stack.deinit();
        try stack.addText(".*\n", .{ .group = .file, .source = "info/exclude" });
        for ([_]walking.Walk.Options{ .{}, .{ .follow_symlinks = true }, .{ .hidden = false }, .{ .ignore = &stack } }) |given| {
            var options = given;
            options.order = .lexical;
            var paths = try walking.expand(gpa, io, case.dir, .{ .pattern = &p }, options);
            defer paths.deinit();
            errdefer std.debug.print("{s}\n", .{case.text});
            try pathsEqual(&paths, case.want);
        }
    }
    // They have one spelling, whatever the names after them have.
    for ([_]sweep.Options{ .{ .case = .ascii }, .{ .case = .unicode }, .{ .normalization = .nfc } }) |options| {
        var here: sweep.Pattern = try .compile(gpa, "./src/*.c", options);
        defer here.deinit();
        var below = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &here }, .{ .order = .lexical });
        defer below.deinit();
        try pathsEqual(&below, &.{ "./src/a.c", "./src/lib.c" });
        var up: sweep.Pattern = try .compile(gpa, "../other/deep/*.c", options);
        defer up.deinit();
        var beside = try walking.expand(gpa, io, src, .{ .pattern = &up }, .{});
        defer beside.deinit();
        try pathsEqual(&beside, &.{"../other/deep/d.c"});
    }
    // An entry whose name starts with a dot stays hidden.
    var hidden: sweep.Pattern = try .compile(gpa, "./src/.hidden/*.c", .{});
    defer hidden.deinit();
    var none = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &hidden }, .{ .hidden = false });
    defer none.deinit();
    try pathsEqual(&none, &.{});
}

fn failedExpansion(gpa_: std.mem.Allocator, dir: std.Io.Dir, p: *const sweep.Pattern) !void {
    var paths = try walking.expand(gpa_, std.testing.io, dir, .{ .pattern = p }, .{ .order = .lexical });
    defer paths.deinit();
}

test "complete Walk survives all allocation failures and Io cancellation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var p: sweep.Pattern = try .compile(gpa, "**/*.c", .{});
    defer p.deinit();
    var allocator: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(allocator.allocator(), failedExpansion, .{ tmp.dir, &p });
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1 } }, .fault = .{ .fail = error.Canceled } }} });
    defer fault.deinit();
    try expect.failure(error.Canceled, walking.Walk.open(gpa, fault.io(), tmp.dir, .{ .pattern = &p }, .{}));
    try expect.equal(@as(u64, 1), fault.count(.dirOpenDir));
}

test "complete Walk symlink policy and ancestor cycles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    tmp.dir.symLink(io, "src", "alias", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(io, "../..", "src/lib/loop", .{ .is_directory = true });
    var p: sweep.Pattern = try .compile(gpa, "**/*.c", .{});
    defer p.deinit();
    var followed = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .follow_symlinks = true, .files_only = true, .order = .lexical });
    defer followed.deinit();
    try pathsEqual(&followed, &.{ "alias/.hidden/c.c", "alias/a.c", "alias/lib.c", "other/deep/d.c", "src/.hidden/c.c", "src/a.c", "src/lib.c" });
    var base: sweep.Pattern = try .compile(gpa, "alias/**/*.c", .{});
    defer base.deinit();
    var ignored = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &base }, .{});
    defer ignored.deinit();
    try expect.equal(@as(usize, 0), ignored.items().len);
}

test "complete Walk propagates directory read faults and closes its handles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var p: sweep.Pattern = try .compile(gpa, "**/*.c", .{});
    defer p.deinit();
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirRead, .n = 1 } }, .fault = .{ .fail = error.SystemResources } }} });
    defer fault.deinit();
    var walk = try walking.Walk.open(gpa, fault.io(), tmp.dir, .{ .pattern = &p }, .{});
    defer walk.deinit(fault.io());
    try expect.failure(error.SystemResources, walk.next(fault.io()));
    try expect.equal(@as(u64, 1), fault.count(.dirRead));
}

test "complete Walk with a set of no entries returns nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var b: sweep.Set.Builder = .init(gpa);
    defer b.deinit();
    var set = try b.build();
    defer set.deinit();
    var cache: sweep.Set.Cache = try .init(gpa, &set, .{});
    defer cache.deinit();
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .set = .{ .set = &set, .cache = &cache } }, .{});
    defer paths.deinit();
    try pathsEqual(&paths, &.{});
}

test "complete Walk in lexical order keeps the matches read before an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |name| {
        var buf: [8]u8 = undefined;
        try tmp.dir.createDirPath(io, name);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/x.c", .{name}), .data = "" });
    }
    var p: sweep.Pattern = try .compile(gpa, "**/*.c", .{});
    defer p.deinit();
    // The walk's root, then the three directories: the last is refused, once
    // the matches of the other two are read.
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 4 } }, .fault = .{ .fail = error.AccessDenied } }} });
    defer fault.deinit();
    var walk = try walking.Walk.open(gpa, fault.io(), tmp.dir, .{ .pattern = &p }, .{ .order = .lexical });
    defer walk.deinit(fault.io());
    try expect.failure(error.AccessDenied, walk.next(fault.io()));
    var previous: [8]u8 = undefined;
    var len: usize = 0;
    var count: usize = 0;
    while (try walk.next(fault.io())) |entry| : (count += 1) {
        try std.testing.expect(std.mem.lessThan(u8, previous[0..len], entry.path));
        try std.testing.expect(std.mem.endsWith(u8, entry.path, "/x.c"));
        len = entry.path.len;
        @memcpy(previous[0..len], entry.path);
    }
    try expect.equal(@as(usize, 2), count);
}

test "complete Walk skips reported link loops and propagates unexpected Io errors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.txt", .data = "" });
    try tmp.dir.createDirPath(io, "inside");
    const root = try tmp.dir.openDir(io, "inside", .{ .iterate = true });
    defer root.close(io);
    root.symLink(io, "../plain.txt", "link.c", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    var p = try sweep.Pattern.compile(gpa, "**/*.c", .{});
    defer p.deinit();
    // A backend can report an unresolved link as either a loop or an
    // unexpected OS status. Test the Io boundary without assuming its mapping.
    for ([_]anyerror{ error.SymLinkLoop, error.Unexpected }) |failure| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .{ .fail = failure } }} });
        defer fault.deinit();
        {
            var walk = try walking.Walk.open(gpa, fault.io(), root, .{ .pattern = &p }, .{ .follow_symlinks = true });
            defer walk.deinit(fault.io());
            if (failure == error.SymLinkLoop) {
                try expect.equal(@as(?walking.Walk.Entry, null), try walk.next(fault.io()));
            } else try expect.failure(error.Unexpected, walk.next(fault.io()));
        }
        try expect.equal(@as(u64, 1), fault.count(.dirStatFile));
        try expect.equal(fault.count(.dirOpenDir), fault.count(.dirClose));
    }
}
