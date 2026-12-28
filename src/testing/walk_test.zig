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

test "a walk through links passes one that leads nowhere, to a name longer than any too" {
    // Not every account may make a link on Windows.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const past: [256]u8 = @splat('n');
    for ([_][2][]const u8{ .{ "missing", "src/gone.c" }, .{ &past, "src/long.c" }, .{ "lib/" ++ &past, "src/under.c" }, .{ "a.c/x", "src/through.c" }, .{ "loop.c", "src/loop.c" }, .{ "a.c", "src/there.c" } }) |link| {
        try tmp.dir.symLink(io, link[0], link[1], .{});
    }
    var p: sweep.Pattern = try .compile(gpa, "src/*.c", .{});
    defer p.deinit();
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .order = .lexical, .follow_symlinks = true });
    defer paths.deinit();
    try pathsEqual(&paths, &.{ "src/a.c", "src/lib.c", "src/there.c" });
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

test "complete Walk steps through `.` and `..` wherever a pattern writes them, as a shell does" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const Case = struct { text: []const u8, options: sweep.Options = .{ .syntax = .glob }, want: []const []const u8 };
    for ([_]Case{
        .{ .text = "*/./*.c", .want = &.{ "src/./a.c", "src/./lib.c" } },
        .{ .text = "*/../other/deep/*.c", .want = &.{ "other/../other/deep/d.c", "src/../other/deep/d.c" } },
        .{ .text = "src/l*/../*.c", .want = &.{ "src/lib/../a.c", "src/lib/../lib.c" } },
        .{ .text = "**/deep/../deep/*.c", .want = &.{"other/deep/../deep/d.c"} },
        .{ .text = "src/**/lib/../a.txt", .want = &.{"src/lib/../a.txt"} },
        .{ .text = "{src,other/.}/../src/lib/*.h", .want = &.{ "other/./../src/lib/b.h", "src/../src/lib/b.h" } },
        // One that ends a pattern is a directory like any other.
        .{ .text = "src/..", .want = &.{"src/.."} },
        .{ .text = "src/l*/{.,..}", .want = &.{ "src/lib/.", "src/lib/.." } },
        // Case and composition find other spellings of the names around it.
        .{ .text = "SRC/./*.C", .options = .{ .case = .ascii }, .want = &.{ "src/./a.c", "src/./lib.c" } },
        .{ .text = "SRC/LIB/../*.C", .options = .{ .case = .unicode }, .want = &.{ "src/lib/../a.c", "src/lib/../lib.c" } },
        .{ .text = "src/lib/../*.c", .options = .{ .normalization = .nfc }, .want = &.{ "src/lib/../a.c", "src/lib/../lib.c" } },
        .{ .text = "src/./*.c", .options = .{ .syntax = .posix }, .want = &.{ "src/./a.c", "src/./lib.c" } },
        // A repeated group holds as many as it is written with.
        .{ .text = "+(./)src/lib", .options = .{ .syntax = .{ .extglob = true } }, .want = &.{"./src/lib"} },
        // No wildcard finds one.
        .{ .text = "src/.*", .want = &.{"src/.hidden"} },
        .{ .text = "src/*", .want = &.{ "src/.hidden", "src/a.c", "src/a.txt", "src/lib", "src/lib.c" } },
        .{ .text = "src/[.]/*.c", .want = &.{} },
        .{ .text = "src/?/*.c", .want = &.{} },
        .{ .text = "src/lib/*./*.c", .want = &.{} },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.text});
        var p: sweep.Pattern = try .compile(gpa, case.text, case.options);
        defer p.deinit();
        for ([_]bool{ false, true }) |follow| {
            var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .order = .lexical, .follow_symlinks = follow });
            defer paths.deinit();
            try pathsEqual(&paths, case.want);
        }
        // A set of the one pattern walks as the pattern does.
        var b: sweep.Set.Builder = .init(gpa);
        defer b.deinit();
        _ = try b.add(case.text, .{ .options = case.options });
        var set = try b.build();
        defer set.deinit();
        var cache: sweep.Set.Cache = try .init(gpa, &set, .{});
        defer cache.deinit();
        var paths = try walking.expand(gpa, io, tmp.dir, .{ .set = .{ .set = &set, .cache = &cache } }, .{ .order = .lexical });
        defer paths.deinit();
        try pathsEqual(&paths, case.want);
    }
}

test "complete Walk of a set steps through `.` and `..` for the entries that write them alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var b: sweep.Set.Builder = .init(gpa);
    defer b.deinit();
    for ([_][]const u8{ "./src/*.c", "src/../other/deep/*.c", "src/../src/a.c", "**/*.h" }) |text| _ = try b.add(text, .{});
    _ = try b.add("src/lib/.", .{ .dir_only = true });
    _ = try b.add("src/./a.txt", .{ .dir_only = true });
    var set = try b.build();
    defer set.deinit();
    var cache: sweep.Set.Cache = try .init(gpa, &set, .{});
    defer cache.deinit();
    const matcher: walking.Matcher = .{ .set = .{ .set = &set, .cache = &cache } };
    var paths = try walking.expand(gpa, io, tmp.dir, matcher, .{ .order = .lexical });
    defer paths.deinit();
    try pathsEqual(&paths, &.{ "./src/a.c", "./src/lib.c", "src/../other/deep/d.c", "src/../src/a.c", "src/lib/.", "src/lib/b.h" });
    var files = try walking.expand(gpa, io, tmp.dir, matcher, .{ .order = .lexical, .files_only = true, .hidden = false });
    defer files.deinit();
    try pathsEqual(&files, &.{ "./src/a.c", "./src/lib.c", "src/../other/deep/d.c", "src/../src/a.c", "src/lib/b.h" });
}

test "complete Walk asks an ignore stack about the path `.` and `..` lead to" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    // Of `src` and below alone, whatever way a walk comes there.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "*.c\n!/lib.c\n" });
    const Case = struct { text: []const u8, want: []const []const u8 };
    for ([_]Case{
        .{ .text = "./src/*.c", .want = &.{"./src/lib.c"} },
        .{ .text = "src/./*.c", .want = &.{"src/./lib.c"} },
        .{ .text = "src/../other/deep/*.c", .want = &.{"src/../other/deep/d.c"} },
        .{ .text = "s*/../other/deep/*.c", .want = &.{"src/../other/deep/d.c"} },
        .{ .text = "o*/../src/*.c", .want = &.{"other/../src/lib.c"} },
        .{ .text = "src/../src/l*/*", .want = &.{} },
    }) |case| for ([_]bool{ false, true }) |follow| {
        errdefer std.debug.print("{s}, following {}\n", .{ case.text, follow });
        var p: sweep.Pattern = try .compile(gpa, case.text, .{});
        defer p.deinit();
        var stack: ignore.Stack = .init(gpa, .{});
        defer stack.deinit();
        try stack.addText("/src/lib/\n", .{ .group = .file, .source = "info/exclude" });
        var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .order = .lexical, .follow_symlinks = follow, .ignore = &stack });
        defer paths.deinit();
        try pathsEqual(&paths, case.want);
    };
}

test "complete Walk asks a directory's ignore file about nothing reached through its `..`" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "*.c\n*.h\n*.txt\n" });
    const src = try tmp.dir.openDir(io, "src", .{});
    defer src.close(io);
    // `src` is the walk's root, whose name the walk does not know.
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "../other/deep/*.c", &.{"../other/deep/d.c"} },
        .{ "l*/../../other/deep/*.c", &.{"lib/../../other/deep/d.c"} },
        // Back below `src`, its file decides again.
        .{ "../src/lib/*.h", &.{} },
        .{ "lib/*.h", &.{} },
    }) |case| for ([_]bool{ false, true }) |follow| {
        errdefer std.debug.print("{s}, following {}\n", .{ case[0], follow });
        var p: sweep.Pattern = try .compile(gpa, case[0], .{});
        defer p.deinit();
        var stack: ignore.Stack = .init(gpa, .{});
        defer stack.deinit();
        var paths = try walking.expand(gpa, io, src, .{ .pattern = &p }, .{ .order = .lexical, .follow_symlinks = follow, .ignore = &stack });
        defer paths.deinit();
        try pathsEqual(&paths, case[1]);
    };
    // A followed link's `..` is the parent of what it links to.
    tmp.dir.symLink(io, "src", "alias", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "top.txt", .data = "" });
    var p: sweep.Pattern = try .compile(gpa, "alias/../*.txt", .{});
    defer p.deinit();
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .follow_symlinks = true, .ignore = &stack });
    defer paths.deinit();
    try pathsEqual(&paths, &.{"alias/../top.txt"});
}

fn failedExpansion(gpa_: std.mem.Allocator, dir: std.Io.Dir, p: *const sweep.Pattern) !void {
    var paths = try walking.expand(gpa_, std.testing.io, dir, .{ .pattern = p }, .{ .order = .lexical });
    defer paths.deinit();
}

fn failedIgnoring(gpa_: std.mem.Allocator, dir: std.Io.Dir, p: *const sweep.Pattern) !void {
    var stack: ignore.Stack = .init(gpa_, .{});
    defer stack.deinit();
    var paths = try walking.expand(gpa_, std.testing.io, dir, .{ .pattern = p }, .{ .follow_symlinks = true, .ignore = &stack });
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
    var up: sweep.Pattern = try .compile(gpa, "s*/../other/./deep/*.c", .{});
    defer up.deinit();
    try std.testing.checkAllAllocationFailures(allocator.allocator(), failedIgnoring, .{ tmp.dir, &up });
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
    // The pattern leads back above a directory, which is no cycle, while a
    // link below it still is one.
    var back: sweep.Pattern = try .compile(gpa, "s*/l*/../../src/**/*.h", .{});
    defer back.deinit();
    var returned = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &back }, .{ .follow_symlinks = true, .order = .lexical });
    defer returned.deinit();
    try pathsEqual(&returned, &.{"src/lib/../../src/lib/b.h"});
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
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&buf, "{s}/x.c", .{name}), .data = "" });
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

test "complete Walk skips links reported to lead nowhere and propagates unexpected Io errors" {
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
    // Systems report an unresolved link differently: a loop, a target through
    // a file as absent or as no directory, or an unexpected OS status. Test
    // the Io boundary without assuming its mapping.
    for ([_]anyerror{ error.SymLinkLoop, error.FileNotFound, error.NotDir, error.Unexpected }) |failure| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .{ .fail = failure } }} });
        defer fault.deinit();
        {
            var walk = try walking.Walk.open(gpa, fault.io(), root, .{ .pattern = &p }, .{ .follow_symlinks = true });
            defer walk.deinit(fault.io());
            if (failure == error.Unexpected) {
                try expect.failure(error.Unexpected, walk.next(fault.io()));
            } else try expect.equal(@as(?walking.Walk.Entry, null), try walk.next(fault.io()));
        }
        try expect.equal(@as(u64, 1), fault.count(.dirStatFile));
        try expect.equal(fault.count(.dirOpenDir), fault.count(.dirClose));
    }
}
