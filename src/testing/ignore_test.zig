//! Ignore stacks against git 2.56.0: t0008-ignores.sh (`check-ignore -v`,
//! each answer's origin as git prints it) and t3001-ls-files-others-exclude.sh
//! (what `ls-files --others` lists), their trees built in a temporary
//! directory.
const std = @import("std");
const expect = @import("shakedown").expect;
const ignore = @import("../ignore.zig");
const walking = @import("../walk.zig");
const scan = @import("../scan.zig");
const Kind = @import("../set.zig").Kind;
const gpa = std.testing.allocator;

fn write(io: std.Io, dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

/// `want` is check-ignore -v's `source:line:pattern`, or null for `::`.
fn expectOrigin(c: *ignore.Checker, path: []const u8, kind: Kind, want: ?[]const u8, excluded: bool) !void {
    const m = try c.match(std.testing.io, path, kind);
    errdefer std.debug.print("path {s}\n", .{path});
    try expect.equal(excluded, m.excluded);
    const w = want orelse return std.testing.expect(m.by == null);
    const by = m.by orelse return error.TestExpectedOrigin;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(w, try std.mem.print(&buf, "{s}:{d}:{s}", .{ by.source, by.line, by.text }));
}

/// t0008's setup: the tree, its three `.gitignore` levels, the global file
/// and `info/exclude`.
fn t0008(io: std.Io, dir: std.Io.Dir) !void {
    try write(io, dir, ".gitignore", "one\nignored-*\ntop-level-dir/\n");
    try write(io, dir, "a/.gitignore", "two*\n*three\n");
    try write(io, dir, "a/b/.gitignore",
        \\four
        \\five
        \\# this comment should affect the line numbers
        \\six
        \\ignored-dir/
        \\# and so should this blank line:
        \\
        \\!on*
        \\!two
        \\
    );
    try write(io, dir, "a/b/ignored-dir/.gitignore", "seven\n");
    try write(io, dir, "global-excludes", "globalone\n!globaltwo\nglobalthree\n");
    try write(io, dir, ".git/info/exclude", "per-repo\n");
}

fn t0008Checker(io: std.Io, dir: std.Io.Dir, global: bool) !ignore.Checker {
    var stack: ignore.Stack = .init(gpa, .{});
    errdefer stack.deinit();
    if (global) try stack.addFile(io, dir, "global-excludes", .{ .group = .file, .source = "global-excludes" }, .follow);
    try stack.addFile(io, dir, ".git/info/exclude", .{ .group = .file, .source = ".git/info/exclude" }, .follow);
    return .init(stack, dir);
}

test "t0008: standard ignores, at the top level and in a subdirectory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try t0008(io, tmp.dir);
    var c = try t0008Checker(io, tmp.dir, false);
    defer c.deinit();
    for ([_][]const u8{ "", "a/" }) |sub| {
        var buf: [64]u8 = undefined;
        try expectOrigin(&c, try std.mem.print(&buf, "{s}non-existent", .{sub}), .file, null, false);
        try expectOrigin(&c, try std.mem.print(&buf, "{s}one", .{sub}), .file, ".gitignore:1:one", true);
        try expectOrigin(&c, try std.mem.print(&buf, "{s}not-ignored", .{sub}), .file, null, false);
        try expectOrigin(&c, try std.mem.print(&buf, "{s}ignored-but-in-index", .{sub}), .file, ".gitignore:2:ignored-*", true);
        try expectOrigin(&c, try std.mem.print(&buf, "{s}ignored-and-untracked", .{sub}), .file, ".gitignore:2:ignored-*", true);
    }
    // Sub-directory local ignore, and the nested include of a negated pattern.
    try expectOrigin(&c, "a/3-three", .file, "a/.gitignore:2:*three", true);
    try expectOrigin(&c, "a/three-not-this-one", .file, null, false);
    try expectOrigin(&c, "a/b/one", .file, "a/b/.gitignore:8:!on*", false);
}

test "t0008: an ignored sub-directory decides everything inside it, its own files unread" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try t0008(io, tmp.dir);
    // git never reads a/b/ignored-dir/.gitignore: one it could not read
    // changes no answer.
    try tmp.dir.deleteFile(io, "a/b/ignored-dir/.gitignore");
    try tmp.dir.createDirPath(io, "a/b/ignored-dir/.gitignore");
    var c = try t0008Checker(io, tmp.dir, false);
    defer c.deinit();
    try expectOrigin(&c, "a/b/ignored-dir", .dir, "a/b/.gitignore:5:ignored-dir/", true);
    for ([_][]const u8{ "a/b/ignored-dir/foo", "a/b/ignored-dir/twoooo", "a/b/ignored-dir/seven" }) |path|
        try expectOrigin(&c, path, .file, "a/b/.gitignore:5:ignored-dir/", true);
    // cd a/b/ignored-dir; check-ignore -v foo twoooo ../one seven ../../one
    try expectOrigin(&c, "a/b/one", .file, "a/b/.gitignore:8:!on*", false);
    try expectOrigin(&c, "a/one", .file, ".gitignore:1:one", true);
}

test "t0008: global ignores, below info/exclude and every directory's file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try t0008(io, tmp.dir);
    {
        var c = try t0008Checker(io, tmp.dir, false);
        defer c.deinit();
        try expectOrigin(&c, "globalone", .file, null, false);
        try expectOrigin(&c, "per-repo", .file, ".git/info/exclude:1:per-repo", true);
        try expectOrigin(&c, "a/globalthree", .file, "a/.gitignore:2:*three", true);
        try expectOrigin(&c, "a/per-repo", .file, ".git/info/exclude:1:per-repo", true);
        try expectOrigin(&c, "a/globaltwo", .file, null, false);
    }
    var c = try t0008Checker(io, tmp.dir, true);
    defer c.deinit();
    try expectOrigin(&c, "globalone", .file, "global-excludes:1:globalone", true);
    try expectOrigin(&c, "per-repo", .file, ".git/info/exclude:1:per-repo", true);
    try expectOrigin(&c, "globalthree", .file, "global-excludes:3:globalthree", true);
    try expectOrigin(&c, "a/globalthree", .file, "a/.gitignore:2:*three", true);
    try expectOrigin(&c, "a/per-repo", .file, ".git/info/exclude:1:per-repo", true);
    try expectOrigin(&c, "not-ignored", .file, null, false);
    try expectOrigin(&c, "globaltwo", .file, "global-excludes:2:!globaltwo", false);
}

test "t0008: info/exclude trumps core.excludesFile" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addText("usually-ignored\n", .{ .group = .file, .source = "global-excludes" });
    try s.addText("!usually-ignored\n", .{ .group = .file, .source = ".git/info/exclude" });
    try std.testing.expect(!s.matchPath("usually-ignored", .file).excluded);
}

fn checkIgnored(s: *ignore.Stack, paths: []const struct { []const u8, Kind, bool }) !void {
    for (paths) |p| {
        errdefer std.debug.print("path {s}\n", .{p[0]});
        try expect.equal(p[2], s.matchPath(p[0], p[1]).excluded);
    }
}

test "t0008: exact prefix matching, with and without a root" {
    for ([_][]const u8{ "/git/\n", "git/\n" }) |text| {
        var s: ignore.Stack = .init(gpa, .{});
        defer s.deinit();
        try s.addText(text, .{ .group = .directory, .base = "a", .source = "a/.gitignore" });
        try checkIgnored(&s, &.{
            .{ "a/git", .dir, true },
            .{ "a/git/foo", .file, true },
            .{ "a/git-foo", .dir, false },
            .{ "a/git-foo/bar", .file, false },
        });
    }
}

test "t0008: directories and ** matches" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addText("data/**\n!data/**/\n!data/**/*.txt\n", .{ .group = .directory, .source = ".gitignore" });
    try checkIgnored(&s, &.{
        .{ "file", .file, false },
        .{ "data/file", .file, true },
        .{ "data/data1/file1", .file, true },
        .{ "data/data1/file1.txt", .file, false },
        .{ "data/data2/file2", .file, true },
        .{ "data/data2/file2.txt", .file, false },
    });
}

test "t0008: ** not confused by a matching leading prefix" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addText("foo**/bar\n", .{ .group = .directory, .source = ".gitignore" });
    try checkIgnored(&s, &.{ .{ "foobar", .file, false }, .{ "foo/bar", .file, true } });
}

test "t0008: whitespace, quoting and backslashes" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addText("whitespace/trailing   \n", .{ .group = .file, .source = "ignore" });
    try checkIgnored(&s, &.{ .{ "whitespace/trailing", .file, true }, .{ "whitespace/untracked", .file, false } });
    var q: ignore.Stack = .init(gpa, .{});
    defer q.deinit();
    try q.addText("whitespace/trailing\\ \\ \n", .{ .group = .file, .source = "ignore" });
    try checkIgnored(&q, &.{ .{ "whitespace/trailing  ", .file, true }, .{ "whitespace/untracked", .file, false } });
    var b: ignore.Stack = .init(gpa, .{});
    defer b.deinit();
    try b.addText("whitespace/trailing 1 \\    \n" ++
        "whitespace/trailing 2 \\\\\\\\\n" ++
        "whitespace/trailing 3 \\\\\\\\ \n" ++
        "whitespace/trailing 4   \\\\\\    \n" ++
        "whitespace/trailing 5 \\\\ \\\\\\   \n" ++
        "whitespace/trailing 6 \\\\a\\\\\n", .{ .group = .file, .source = "ignore" });
    try checkIgnored(&b, &.{
        .{ "whitespace/trailing 1  ", .file, true },
        .{ "whitespace/trailing 2 \\\\", .file, true },
        .{ "whitespace/trailing 3 \\\\", .file, true },
        .{ "whitespace/trailing 4   \\ ", .file, true },
        .{ "whitespace/trailing 5 \\ \\ ", .file, true },
        .{ "whitespace/trailing 6 \\a\\", .file, true },
        .{ "whitespace/untracked", .file, false },
    });
}

test "t0008: links followed in the global files, refused in the tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "ignore", "*\n");
    // A symbolic link needs a privilege on Windows.
    tmp.dir.symLink(io, "ignore", "symlink", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    {
        var s: ignore.Stack = .init(gpa, .{});
        defer s.deinit();
        try s.addFile(io, tmp.dir, "symlink", .{ .group = .file, .source = "symlink" }, .follow);
        try std.testing.expect(s.matchPath("file", .file).excluded);
    }
    try tmp.dir.symLink(io, "ignore", ".gitignore", .{});
    var refused: ignore.Stack = .init(gpa, .{});
    defer refused.deinit();
    try expect.failure(error.LinkRefused, refused.addDirectory(io, tmp.dir, ""));
    // git warns and goes on: the file is absent, and said to be.
    var warned: ignore.Stack = .init(gpa, .{ .unreadable = .skip });
    defer warned.deinit();
    try warned.addDirectory(io, tmp.dir, "");
    try std.testing.expect(!warned.matchPath("file", .file).excluded);
    try expect.equal(1, warned.skipped().len);
    try std.testing.expectEqualStrings(".gitignore", warned.skipped()[0].source);
    try expect.equal(error.LinkRefused, warned.skipped()[0].reason);
}

test "t0008: a file past the limit is refused, or skipped and said to be" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "a-long-enough-line\n");
    var refused: ignore.Stack = .init(gpa, .{ .max_file = .fromRaw(8) });
    defer refused.deinit();
    try expect.failure(error.FileTooLarge, refused.addDirectory(io, tmp.dir, ""));
    var warned: ignore.Stack = .init(gpa, .{ .max_file = .fromRaw(8), .unreadable = .skip });
    defer warned.deinit();
    try warned.addDirectory(io, tmp.dir, "");
    try expect.equal(error.FileTooLarge, warned.skipped()[0].reason);
}

/// t3001's tree: four directories of `a.1` to `a.8`, three `#` files, and
/// the per-directory files.
fn t3001(io: std.Io, dir: std.Io.Dir, crlf: bool) !void {
    for ([_][]const u8{ ".", "one", "one/two", "three" }) |d| {
        for (1..9) |i| {
            var buf: [32]u8 = undefined;
            try write(io, dir, try std.mem.print(&buf, "{s}/a.{d}", .{ d, i }), "");
        }
    }
    for ([_][]const u8{ "#ignore1", "#ignore2", "#hidden" }) |name| try write(io, dir, name, "");
    try write(io, dir, ".gitignore", if (crlf) "*.1\r\n/*.3\r\n!*.6\r\n" else "*.1\n/*.3\n!*.6\n");
    try write(io, dir, "one/.gitignore", "*.2\ntwo/*.4\n!*.7\n*.8\n");
    try write(io, dir, "one/two/.gitignore", "!*.2\n!*.8\n");
}

/// `ls-files --others` with the stack: every file the walk returns.
fn others(io: std.Io, dir: std.Io.Dir, stack: *ignore.Stack, want: []const []const u8) !void {
    var paths = try walking.expand(gpa, io, dir, .everything, .{ .files_only = true, .order = .lexical, .ignore = stack });
    defer paths.deinit();
    errdefer for (paths.items()) |entry| std.debug.print("{s}\n", .{entry.path});
    try expect.equal(want.len, paths.items().len);
    for (paths.items(), want) |entry, name| try std.testing.expectEqualStrings(name, entry.path);
}

test "t3001: --exclude, --exclude-per-directory and --exclude-from, with LF and CRLF lines" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |crlf| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try t3001(io, tmp.dir, crlf);
        var stack: ignore.Stack = .init(gpa, .{});
        defer stack.deinit();
        try stack.addText(".gitignore\n\\#ignore1\n\\#ignore2*\n\\#hid*n\noutput\nexpect\n.gitignore\n*.7\n!*.8\n", .{ .group = .file, .source = ".git/ignore" });
        try stack.addPatterns(&.{"*.6"}, .{ .group = .command_line, .source = "--exclude" });
        try others(io, tmp.dir, &stack, &.{
            "a.2",         "a.4",         "a.5",         "a.8",
            "one/a.3",     "one/a.4",     "one/a.5",     "one/a.7",
            "one/two/a.2", "one/two/a.3", "one/two/a.5", "one/two/a.7",
            "one/two/a.8", "three/a.2",   "three/a.3",   "three/a.4",
            "three/a.5",   "three/a.8",
        });
    }
}

test "t3001: trailing slashes, negations and excluded directories" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addPatterns(&.{ "one/", "two/", "one/a.1/" }, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&s, &.{
        .{ "one/a.1", .file, true },
        .{ "one/two/a.1", .file, true },
        .{ "two", .file, false },
        .{ "a.1", .file, false },
    });
    var n: ignore.Stack = .init(gpa, .{});
    defer n.deinit();
    try n.addPatterns(&.{ "a.*", "!a.1" }, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&n, &.{ .{ "a.1", .file, false }, .{ "a.2", .file, true } });
    var d: ignore.Stack = .init(gpa, .{});
    defer d.deinit();
    try d.addPatterns(&.{ "one", "!one/a.1" }, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&d, &.{.{ "one/a.1", .file, true }});
    var c: ignore.Stack = .init(gpa, .{});
    defer c.deinit();
    try c.addPatterns(&.{ "!one", "one/a.1" }, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&c, &.{ .{ "one/a.1", .file, true }, .{ "one/a.2", .file, false } });
}

test "t3001: subdirectory ignore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "/.gitignore\nl1\n");
    try write(io, tmp.dir, "l1/.gitignore", "l2\n");
    try write(io, tmp.dir, "l1/l2/l1", "");
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    try others(io, tmp.dir, &stack, &.{});
}

test "t3001: ** patterns" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addPatterns(&.{"**/a.1"}, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&s, &.{ .{ "a.1", .file, true }, .{ "one/a.1", .file, true }, .{ "one/two/a.1", .file, true }, .{ "one/a.2", .file, false } });
    var p: ignore.Stack = .init(gpa, .{});
    defer p.deinit();
    try p.addPatterns(&.{ "one**a.1", "/three/a.3[abc]" }, .{ .group = .command_line, .source = "--exclude" });
    try checkIgnored(&p, &.{ .{ "one/a.1", .file, false }, .{ "three/a.3", .file, false } });
}

test "command-line patterns outrank every directory's, whenever they were added" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addPatterns(&.{"*.6"}, .{ .group = .command_line, .source = "--exclude" });
    try s.addText("!*.6\n", .{ .group = .directory, .source = ".gitignore" });
    try s.addText("!*.6\n", .{ .group = .directory, .base = "one", .source = "one/.gitignore" });
    try checkIgnored(&s, &.{ .{ "a.6", .file, true }, .{ "one/a.6", .file, true } });
}

test "a directory's file decides about no path that leaves the directory by a `..`" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    try s.addText("*.c\n", .{ .group = .directory, .source = ".gitignore" });
    try s.addText("*.h\n", .{ .group = .directory, .base = "link", .source = "link/.gitignore" });
    try s.addText("*.o\n", .{ .group = .directory, .base = "..", .source = "../.gitignore" });
    try s.addText("*.log\n", .{ .group = .file, .source = "info/exclude" });
    for ([_]struct { []const u8, bool }{
        .{ "a.c", true },
        .{ "..a/x.c", true },
        .{ "../x.c", false },
        .{ "../../x.c", false },
        .{ "link/x.h", true },
        .{ "link/../x.h", false },
        .{ "../x.o", true },
        .{ "../../x.o", false },
        // The other groups' lines hold wherever the path leads.
        .{ "../x.log", true },
        .{ "link/../x.log", true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try expect.equal(case[1], s.match(case[0], .file).excluded);
        try expect.equal(case[1], s.matchPath(case[0], .file).excluded);
    }
}

test "a walk drops a directory's levels as it leaves it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "x/.gitignore", "*.log\n");
    try write(io, tmp.dir, "x/a.log", "");
    try write(io, tmp.dir, "y/b.log", "");
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    const before = stack.mark();
    try others(io, tmp.dir, &stack, &.{ "x/.gitignore", "y/b.log" });
    try expect.equal(before, stack.mark());
}

/// What a level holds to answer about a path's prefixes: table slots,
/// automaton nodes and bytes of DFA cache.
fn heldForPrefixes(level: anytype) usize {
    var held: usize = 0;
    for (level.set.parts, level.cache.parts) |*part, *cache| {
        const tables = &part.strategies;
        for ([_]usize{ tables.exact.slots.len, tables.basename.slots.len, tables.extension.slots.len, tables.prefix.slots.len, tables.component_prefix.slots.len, tables.suffixes.len }) |n| held += n;
        held += part.automaton.nodes.len + cache.lazy.memory.len;
    }
    return held;
}

test "a walk builds of a directory's ignore file what its entries are asked with" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "*.o\nbuild/\n/root.txt\nnode_modules\n!keep.o\ntmp*\n");
    // Every growth an allocation, so both stacks are counted alike.
    var no_resize: shake.alloc.NoResize = .init(gpa);
    var added_counts: std.testing.FailingAllocator = .init(no_resize.allocator(), .{});
    var added: ignore.Stack = .init(added_counts.allocator(), .{});
    defer added.deinit();
    try added.addDirectory(io, tmp.dir, "");
    try std.testing.expect(heldForPrefixes(&added.levels.items[0]) > 0);

    var entered_counts: std.testing.FailingAllocator = .init(no_resize.allocator(), .{});
    var entered: ignore.Stack = .init(entered_counts.allocator(), .{});
    defer entered.deinit();
    var walk: walking.Walk = try .open(gpa, io, tmp.dir, .everything, .{ .ignore = &entered });
    defer walk.deinit(io);
    try expect.equal(1, entered.levels.items.len);
    try expect.equal(0, heldForPrefixes(&entered.levels.items[0]));
    try std.testing.expect(entered_counts.allocations < added_counts.allocations);
    // The smallest DFA cache alone is 8 KiB.
    try std.testing.expect(entered_counts.allocated_bytes + 8 * 1024 <= added_counts.allocated_bytes);
    // Both decide alike, a path's parents considered or not.
    for ([_][]const u8{ "a.o", "keep.o", "x/keep.o", "root.txt", "x/root.txt", "build", "build/keep.o", "x/build/a", "tmp1", "x/tmp1/keep.o", "a.c", "x/", "/a.o", "" }) |path| {
        for ([_]Kind{ .file, .dir }) |kind| {
            try expect.equal(added.match(path, kind).excluded, entered.match(path, kind).excluded);
            try expect.equal(added.matchPath(path, kind).excluded, entered.matchPath(path, kind).excluded);
        }
    }
}

test "a walk starting below a pattern's base reads the ignore files above it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "*.o\n");
    try write(io, tmp.dir, "src/lib/.gitignore", "!keep.o\n");
    for ([_][]const u8{ "src/lib/a.o", "src/lib/keep.o", "src/lib/b.c" }) |path| try write(io, tmp.dir, path, "");
    try write(io, tmp.dir, "build/out.c", "");
    try write(io, tmp.dir, "build/.gitignore", "");
    const glob = @import("../glob.zig");
    var p: glob.Pattern = try .compile(gpa, "src/lib/*", .{});
    defer p.deinit();
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .files_only = true, .order = .lexical, .ignore = &stack });
    defer paths.deinit();
    try expect.equal(3, paths.items().len);
    try std.testing.expectEqualStrings("src/lib/.gitignore", paths.items()[0].path);
    try std.testing.expectEqualStrings("src/lib/b.c", paths.items()[1].path);
    try std.testing.expectEqualStrings("src/lib/keep.o", paths.items()[2].path);
    // A base its stack excludes yields nothing.
    var b: glob.Pattern = try .compile(gpa, "build/*", .{});
    defer b.deinit();
    try stack.addPatterns(&.{"build/"}, .{ .group = .command_line, .source = "--exclude" });
    var none = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &b }, .{ .files_only = true, .ignore = &stack });
    defer none.deinit();
    try expect.equal(0, none.items().len);
}

/// `x00*` to `x32*`: more lines than a set scans, each one the automaton's,
/// so a question builds the states its path reaches.
fn automatonLevel(stack: *ignore.Stack) !void {
    var names: [scan.max_entries + 1][4]u8 = undefined;
    var lines: [names.len][]const u8 = undefined;
    for (&names, &lines, 0..) |*name, *text, i| text.* = try std.mem.print(name, "x{d:0>2}*", .{i});
    try stack.addPatterns(&lines, .{ .group = .command_line, .source = "--exclude" });
}

test "a walk asks its ignore files only about what its pattern takes or enters" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        try write(io, tmp.dir, try std.mem.print(&buf, "x{d:0>2}.h", .{i}), "");
    }
    try tmp.dir.createDirPath(io, "x32");
    try write(io, tmp.dir, "wanted.c", "");
    const glob = @import("../glob.zig");
    var p: glob.Pattern = try .compile(gpa, "*.c", .{});
    defer p.deinit();
    var walked: ignore.Stack = .init(gpa, .{});
    defer walked.deinit();
    try automatonLevel(&walked);
    var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .ignore = &walked });
    defer paths.deinit();
    try expect.equal(1, paths.items().len);
    try std.testing.expectEqualStrings("wanted.c", paths.items()[0].path);
    // The states a stack builds asked about that one path alone.
    var asked: ignore.Stack = .init(gpa, .{});
    defer asked.deinit();
    try automatonLevel(&asked);
    try std.testing.expect(!asked.match("wanted.c", .file).excluded);
    const states = asked.levels.items[0].cache.stats().states;
    try std.testing.expect(states > 0);
    try expect.equal(states, walked.levels.items[0].cache.stats().states);
}

test "a checker reads each directory's files once, and again after one failed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "a/b/.gitignore", "*.log\n");
    try write(io, tmp.dir, "a/.gitignore", "!*.log\n");
    // A directory where a file is: unreadable until it is a file.
    try tmp.dir.createDirPath(io, "c/.gitignore");
    var c: ignore.Checker = .init(.init(gpa, .{}), tmp.dir);
    defer c.deinit();
    try std.testing.expect((try c.match(io, "a/b/x.log", .file)).excluded);
    try std.testing.expect(!(try c.match(io, "a/x.log", .file)).excluded);
    try expect.equal(2, c.stack.levels.items.len);
    try std.testing.expect(std.meta.isError(c.match(io, "c/x.log", .file)));
    try tmp.dir.deleteDir(io, "c/.gitignore");
    try write(io, tmp.dir, "c/.gitignore", "*.log\n");
    try std.testing.expect((try c.match(io, "c/x.log", .file)).excluded);
}

test "a checker asks the levels above a path, however many it has read" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "*.o\n");
    var c: ignore.Checker = .init(.init(gpa, .{}), tmp.dir);
    defer c.deinit();
    var buf: [32]u8 = undefined;
    for (0..40) |i| {
        try write(io, tmp.dir, try std.mem.print(&buf, "d{d}/.gitignore", .{i}), "*.log\n");
        try std.testing.expect(!(try c.match(io, try std.mem.print(&buf, "d{d}/x.c", .{i}), .file)).excluded);
    }
    try expect.equal(41, c.stack.levels.items.len);
    // A pass a question never starts still stands on this subject.
    for (c.stack.levels.items) |*level| level.walking = .{ .set = &level.set, .cache = &level.cache, .subject = "unasked", .kind = .file };
    try std.testing.expect((try c.match(io, "d7/x.log", .file)).excluded);
    var asked: usize = 0;
    for (c.stack.levels.items) |*level| {
        const unasked = if (level.walking) |pass| std.mem.eql(u8, pass.subject, "unasked") else false;
        asked += @intFromBool(!unasked);
    }
    // The root's and d7's.
    try expect.equal(2, asked);
}

test "a directory one of whose files fails adds none of them, however often it is asked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "a/.gitignore", "*.log\n");
    // A directory where the second file is.
    try tmp.dir.createDirPath(io, "a/.ignore");
    const names: []const []const u8 = &.{ ".gitignore", ".ignore" };
    var c: ignore.Checker = .init(.init(gpa, .{ .file_names = names }), tmp.dir);
    defer c.deinit();
    for (0..2) |_| {
        try std.testing.expect(std.meta.isError(c.match(io, "a/x.log", .file)));
        try expect.equal(0, c.stack.levels.items.len);
    }
    // A file skipped before the one that fails is not listed either.
    const fault = try shake.FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } },
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 2 } }, .fault = .{ .fail = error.Canceled } },
    } });
    defer fault.deinit();
    var stack: ignore.Stack = .init(gpa, .{ .file_names = names, .unreadable = .skip });
    defer stack.deinit();
    try expect.failure(error.Canceled, stack.addDirectory(fault.io(), tmp.dir, ""));
    try expect.equal(0, stack.skipped().len);
}

test "a file below a name that is itself a file is absent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // As in a linked worktree, whose `.git` is a file.
    try write(io, tmp.dir, ".git", "gitdir: elsewhere\n");
    for ([_]ignore.Unreadable{ .fail, .skip }) |unreadable| for ([_]ignore.Links{ .follow, .refuse }) |links| {
        var stack: ignore.Stack = .init(gpa, .{ .unreadable = unreadable });
        defer stack.deinit();
        try stack.addFile(io, tmp.dir, ".git/info/exclude", .{ .group = .file, .source = ".git/info/exclude" }, links);
        try expect.equal(0, stack.levels.items.len);
        try expect.equal(0, stack.skipped().len);
    };
}

test "a checker reads no ignore file through a link, however far below it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "real/.gitignore", "*.c\n");
    try write(io, tmp.dir, "real/sub/.gitignore", "*.c\n");
    try write(io, tmp.dir, "tree/file", "");
    const root = try tmp.dir.openDir(io, "tree", .{});
    defer root.close(io);
    const target = try tmp.dir.realPathFileAlloc(io, "real", gpa);
    defer gpa.free(target);
    root.symLink(io, target, "link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    var c: ignore.Checker = .init(.init(gpa, .{}), root);
    defer c.deinit();
    for (0..2) |_| for ([_][]const u8{ "link/x.c", "link/sub/x.c", "file/sub/x.c", "absent/sub/x.c" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expect(!(try c.match(io, path, .file)).excluded);
        try expect.equal(0, c.stack.levels.items.len);
    };
    // A directory that was not there is read once it is.
    try write(io, root, "absent/sub/.gitignore", "*.c\n");
    try std.testing.expect((try c.match(io, "absent/sub/x.c", .file)).excluded);
}

test "a checker reads nothing of the tree but its root for a path that starts with a slash" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "*.o\n");
    try write(io, tmp.dir, "a/.gitignore", "*.c\n");
    var c: ignore.Checker = .init(.init(gpa, .{}), tmp.dir);
    defer c.deinit();
    for ([_][]const u8{ "/a/x.c", "/a/b/x.c", "/", "//", "//a/x.c", "" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expect(!(try c.match(io, path, .file)).excluded);
        try expect.equal(1, c.stack.levels.items.len);
    }
}

test "a checker hands its stack back with every level it read, the caller's first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "a/.gitignore", "!keep.log\n");
    var stack: ignore.Stack = .init(gpa, .{});
    try stack.addText("*.log\n", .{ .group = .file, .source = "info/exclude" });
    var c: ignore.Checker = .init(stack, tmp.dir);
    try std.testing.expect(!(try c.match(io, "a/keep.log", .file)).excluded);
    // The checker is done: its stack is the caller's again, nothing left behind.
    var back = c.toStack();
    defer back.deinit();
    try expect.equal(2, back.levels.items.len);
    const m = back.matchPath("a/keep.log", .file);
    try std.testing.expect(!m.excluded);
    try std.testing.expectEqualStrings("a/.gitignore", m.by.?.source);
    try std.testing.expect(back.matchPath("a/x.log", .file).excluded);
}

test "a checker reads again what it was told to forget, there and below, and keeps the rest" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |inside| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        // The same tree, alone or below the directory a stack's paths start at.
        try write(io, tmp.dir, "tree/.gitignore", "*.root\n");
        try write(io, tmp.dir, "tree/a/.gitignore", "*.old\n");
        try write(io, tmp.dir, "tree/a/b/.gitignore", "*.deep\n");
        try write(io, tmp.dir, "tree/ab/.gitignore", "*.beside\n");
        const root = try tmp.dir.openDir(io, "tree", .{});
        defer root.close(io);
        var stack: ignore.Stack = .init(gpa, .{});
        if (inside) stack.tree = try gpa.dupe(u8, "tree");
        stack.addText("*.given\n", .{ .group = .directory, .base = if (inside) "tree/a" else "a", .source = "given" }) catch |err| {
            stack.deinit();
            return err;
        };
        var c: ignore.Checker = .init(stack, root);
        defer c.deinit();
        // Before anything was read there is nothing to forget.
        c.forget("a");
        for ([_][]const u8{ "x.root", "a/x.old", "a/b/x.deep", "ab/x.beside", "a/x.given" }) |path| {
            errdefer std.debug.print("{s}\n", .{path});
            try std.testing.expect((try c.match(io, path, .file)).excluded);
        }
        try expect.equal(5, c.stack.levels.items.len);

        // Another directory at the name, whose rules are its own.
        try tmp.dir.rename("tree/a", tmp.dir, "gone", io);
        try write(io, tmp.dir, "tree/a/.gitignore", "*.new\n");
        try tmp.dir.createDirPath(io, "tree/a/b");
        c.forget("a");
        try expect.equal(3, c.stack.levels.items.len);
        for ([_]struct { []const u8, bool }{
            .{ "a/x.new", true },   .{ "a/x.old", false },      .{ "a/b/x.deep", false },
            .{ "a/b/x.new", true }, .{ "ab/x.beside", true },   .{ "x.root", true },
            .{ "a/x.given", true }, .{ "a/b/x.beside", false },
        }) |case| {
            errdefer std.debug.print("{s}\n", .{case[0]});
            try expect.equal(case[1], (try c.match(io, case[0], .file)).excluded);
        }

        // One without a file of its own, one never read, and one whose name is
        // longer than any asked about.
        try write(io, tmp.dir, "tree/a/b/.gitignore", "*.late\n");
        try std.testing.expect(!(try c.match(io, "a/b/x.late", .file)).excluded);
        c.forget("never/read");
        c.forget(&@as([300]u8, @splat('n')));
        c.forget("a/b");
        try std.testing.expect((try c.match(io, "a/b/x.late", .file)).excluded);

        // The whole tree: the caller's level alone is left.
        c.forget("");
        try expect.equal(1, c.stack.levels.items.len);
        try expect.equal(0, c.read.count());
        try expect.equal(0, c.under.count());
        try std.testing.expect((try c.match(io, "a/b/x.late", .file)).excluded);
        try std.testing.expect((try c.match(io, "a/x.given", .file)).excluded);
    }
}

test "a checker forgets what it skipped with the directory it was skipped in" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory where each file is.
    try tmp.dir.createDirPath(io, "a/.gitignore");
    try tmp.dir.createDirPath(io, "b/.gitignore");
    var c: ignore.Checker = .init(.init(gpa, .{ .unreadable = .skip }), tmp.dir);
    defer c.deinit();
    for ([_][]const u8{ "a/x", "b/x" }) |path| try std.testing.expect(!(try c.match(io, path, .file)).excluded);
    try expect.equal(2, c.stack.skipped().len);
    c.forget("a");
    try expect.equal(1, c.stack.skipped().len);
    try std.testing.expectEqualStrings("b/.gitignore", c.stack.skipped()[0].source);
}

test "a checker that runs out of memory while it reads can forget and be asked again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "a/b/.gitignore", "*.log\n");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        var c: ignore.Checker = .init(.init(failing.allocator(), .{}), tmp.dir);
        defer c.deinit();
        const answered = if (c.match(io, "a/b/x.log", .file)) |_| true else |err| failed: {
            try expect.equal(error.OutOfMemory, err);
            break :failed false;
        };
        c.forget("a/b");
        c.forget("a");
        try expect.equal(0, c.stack.levels.items.len);
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect((try c.match(io, "a/b/x.log", .file)).excluded);
        if (answered) break;
    }
}

const shake = @import("shakedown");
const gen = @import("gen.zig");
const dowild = @import("dowild.zig");
const gitignore = @import("../gitignore.zig");

/// One level of the model: what the stack was given.
const ModelLevel = struct { group: ignore.Group, base: []const u8, patterns: []const []const u8 };

/// git's `last_matching_pattern_from_list` for one level: its lines last
/// to first, a slash-free glob against the base name (`match_basename`),
/// any other against the path below the base (`match_pathname`).
fn modelLevel(level: ModelLevel, path: []const u8, kind: Kind, fold: bool) ?usize {
    const rel = if (level.base.len == 0) path else if (path.len > level.base.len and path[level.base.len] == '/' and std.mem.startsWith(u8, path, level.base)) path[level.base.len + 1 ..] else return null;
    var i = level.patterns.len;
    while (i > 0) {
        i -= 1;
        const line = gitignore.parsePattern(level.patterns[i]) orelse continue;
        if (line.entry.dir_only and kind != .dir) continue;
        const anywhere = line.entry.options.anywhere;
        const subject = if (anywhere) rel[if (std.mem.findScalarLast(u8, rel, '/')) |slash| slash + 1 else 0..] else rel;
        if (dowild.match(line.pattern, subject, .{ .pathname = !anywhere, .case_fold = fold }) catch false) return i;
    }
    return null;
}

const ModelHit = struct { level: usize, line: usize, negated: bool };

/// git's `last_matching_pattern_from_lists`: the groups highest first, the
/// levels of one group last added first.
fn modelDecide(levels: []const ModelLevel, path: []const u8, kind: Kind, fold: bool) ?ModelHit {
    for ([_]ignore.Group{ .command_line, .directory, .file }) |group| {
        var l = levels.len;
        while (l > 0) {
            l -= 1;
            if (levels[l].group != group) continue;
            const line = modelLevel(levels[l], path, kind, fold) orelse continue;
            return .{ .level = l, .line = line, .negated = gitignore.parsePattern(levels[l].patterns[line]).?.negated };
        }
    }
    return null;
}

/// git's walk: each directory above the path decided first, by the levels
/// above it; an excluded one decides.
fn modelPath(levels: []const ModelLevel, path: []const u8, kind: Kind, fold: bool) ?ModelHit {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        if (modelDecide(levels, path[0..slash], .dir, fold)) |hit| if (!hit.negated) return hit;
    }
    return modelDecide(levels, path, kind, fold);
}

const bases = [_][]const u8{ "", "a", "a/b", "b" };
const components = [_][]const u8{ "a", "b", "ab", "A" };

fn stackAgainstGit(_: void, c: *shake.Case) anyerror!void {
    const s = c.source;
    const fold = gen.oneIn(s, 4);
    var pattern_bufs: [6][4][12]u8 = undefined;
    var pattern_lists: [6][4][]const u8 = undefined;
    var levels: [6]ModelLevel = undefined;
    const count = gen.index(s, levels.len + 1);
    var stack: ignore.Stack = .init(gpa, .{ .case = if (fold) .ascii_git else .sensitive });
    defer stack.deinit();
    var names: [6][2]u8 = undefined;
    var marks: [6]ignore.Mark = undefined;
    for (levels[0..count], 0..) |*level, l| {
        marks[l] = stack.mark();
        const n = 1 + gen.index(s, 4);
        for (pattern_lists[l][0..n], pattern_bufs[l][0..n]) |*p, *buf| p.* = gen.string(s, buf, &gen.git_pattern);
        level.* = .{ .group = @fromBackingInt(@intCast(gen.index(s, 3))), .base = bases[gen.index(s, bases.len)], .patterns = pattern_lists[l][0..n] };
        names[l] = .{ 'L', '0' + @as(u8, @intCast(l)) };
        // As a caller adds it, or as a walk does.
        stack.walked = gen.oneIn(s, 2);
        try stack.addPatterns(level.patterns, .{ .group = level.group, .base = level.base, .source = &names[l] });
    }
    var path_buf: [32]u8 = undefined;
    var len: usize = 0;
    for (0..1 + gen.index(s, 4)) |depth| {
        if (depth > 0) {
            path_buf[len] = '/';
            len += 1;
        }
        const part = components[gen.index(s, components.len)];
        @memcpy(path_buf[len..][0..part.len], part);
        len += part.len;
    }
    const path = path_buf[0..len];
    const kind: Kind = if (gen.oneIn(s, 2)) .dir else .file;
    try decidesAsGit(&stack, levels[0..count], path, kind, fold);
    if (count == 0) return;
    // Popped back, it decides by the levels that are left.
    const left = gen.index(s, count);
    stack.popTo(marks[left]);
    try decidesAsGit(&stack, levels[0..left], path, kind, fold);
}

fn decidesAsGit(stack: *ignore.Stack, levels: []const ModelLevel, path: []const u8, kind: Kind, fold: bool) !void {
    const want = modelPath(levels, path, kind, fold);
    const got = stack.matchPath(path, kind);
    const agree = if (want) |hit| blk: {
        const by = got.by orelse break :blk false;
        break :blk got.excluded == !hit.negated and by.line == hit.line + 1 and by.source[1] == '0' + hit.level;
    } else got.by == null and !got.excluded;
    if (!agree) {
        std.debug.print("path {s} ({t}, fold {}): git {any}, stack {any}\n", .{ path, kind, fold, want, got });
        for (levels) |level| std.debug.print("  {t} '{s}': {any}\n", .{ level.group, level.base, level.patterns });
        return error.TestUnexpectedResult;
    }
}

test "fuzz: a stack decides every path as git's own walk over its lists does" {
    try shake.check(gpa, {}, stackAgainstGit, .{ .cases = 2000 });
}

fn anyBytes(_: void, c: *shake.Case) anyerror!void {
    const s = c.source;
    var text_buf: [512]u8 = undefined;
    const text = text_buf[0..gen.index(s, text_buf.len + 1)];
    s.bytes(text);
    var path_buf: [64]u8 = undefined;
    const path = path_buf[0..gen.index(s, path_buf.len + 1)];
    s.bytes(path);
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    stack.addText(text, .{ .group = .directory, .source = "fuzz" }) catch |err| switch (err) {
        error.PatternTooLong => {},
        else => |e| return e,
    };
    stack.addPatterns(&.{text}, .{ .group = .command_line, .source = "fuzz" }) catch |err| switch (err) {
        error.PatternTooLong => {},
        else => |e| return e,
    };
    const whole = stack.matchPath(path, .file);
    const alone = stack.match(path, .file);
    // The path alone cannot be excluded where its parents are not and the
    // whole path is let through.
    if (alone.excluded and !whole.excluded and whole.by == null) return error.TestUnexpectedResult;
}

test "fuzz: any bytes as an ignore file and a path decide or are a named refusal" {
    try shake.check(gpa, {}, anyBytes, .{ .cases = 2000 });
}

test "every allocation a stack makes can fail, and leaves it as it was" {
    var no_resize = shake.alloc.NoResize.init(gpa);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn exercise(a: std.mem.Allocator) !void {
            var s: ignore.Stack = .init(a, .{ .case = .ascii_git });
            defer s.deinit();
            try s.addText("*.LOG\n!keep.log\n/blocked/\n!blocked/keep.log\n", .{ .group = .directory, .source = ".gitignore" });
            const kept = s.mark();
            try s.addPatterns(&.{ "!special.log", "x/" }, .{ .group = .command_line, .base = "sub", .source = "--exclude" });
            try std.testing.expect(s.matchPath("a.log", .file).excluded);
            try std.testing.expect(!s.matchPath("sub/special.log", .file).excluded);
            try std.testing.expect(s.matchPath("blocked/keep.log", .file).excluded);
            s.popTo(kept);
            try std.testing.expect(s.matchPath("sub/special.log", .file).excluded);
        }
    }.exercise, .{});
}

test "a line of any length is read, and the lines beside it decide as ever" {
    const io = std.testing.io;
    const long: [9000]u8 = @splat('x');
    // Each is longer than one compiled pattern takes: a name, a name under a
    // wildcard, one with a unit for every byte, one that matches any name
    // that starts with `s`, and one git's wildmatch aborts on.
    const any: [9000]u8 = @splat('?');
    const stars: [9000]u8 = @splat('*');
    for ([_]struct { line: []const u8, takes: ?[]const u8 }{
        .{ .line = &long, .takes = &long },
        .{ .line = "*" ++ &long, .takes = "a" ++ &long },
        .{ .line = &any, .takes = &long },
        .{ .line = "s" ++ &stars, .takes = "some" },
        .{ .line = &long ++ "[", .takes = null },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const text = try std.mem.concat(gpa, u8, &.{ "/secret\n", case.line, "\n*.log\n!keep.log\n" });
        defer gpa.free(text);
        try write(io, tmp.dir, ".gitignore", text);
        for ([_]ignore.Unreadable{ .fail, .skip }) |unreadable| {
            var c: ignore.Checker = .init(.init(gpa, .{ .unreadable = unreadable }), tmp.dir);
            defer c.deinit();
            try expectOrigin(&c, "a.log", .file, ".gitignore:3:*.log", true);
            try expectOrigin(&c, "keep.log", .file, ".gitignore:4:!keep.log", false);
            try std.testing.expect((try c.match(io, "secret", .file)).excluded);
            try expectOrigin(&c, "a", .file, null, false);
            if (case.takes) |path| try expect.equal(2, (try c.match(io, path, .file)).by.?.line);
            try expect.equal(0, c.stack.skipped().len);
        }
    }
    var given: ignore.Stack = .init(gpa, .{});
    defer given.deinit();
    try given.addPatterns(&.{ "secret", &long }, .{ .group = .command_line, .source = "--exclude" });
    try std.testing.expect(given.match("secret", .file).excluded);
    try std.testing.expect(given.match(&long, .file).excluded);
}

test "an origin's text is the line as git check-ignore -v names it: no CR, no trailing spaces it trims" {
    var s: ignore.Stack = .init(gpa, .{});
    defer s.deinit();
    // git 2.56's answers for this file: `x.o`, `y.o`, `a\ `, `z.o`.
    try s.addText("x.o  \ny.o\r\na\\ \nz.o \r\n", .{ .group = .directory, .source = ".gitignore" });
    for ([_]struct { []const u8, []const u8 }{
        .{ "x.o", "x.o" },
        .{ "y.o", "y.o" },
        .{ "a ", "a\\ " },
        .{ "z.o", "z.o" },
    }) |case| {
        const m = s.match(case[0], .file);
        try std.testing.expect(m.excluded);
        try std.testing.expectEqualStrings(case[1], m.by.?.text);
    }
}

test "a byte order mark a file begins with is no part of its first line" {
    const mark = "\xEF\xBB\xBF";
    const Case = struct { text: []const u8, path: []const u8, want: ?[]const u8, excluded: bool };
    // git 2.56.1's `check-ignore -v -n` for each file and path.
    for ([_]Case{
        .{ .text = mark ++ "one\ntwo\n", .path = "one", .want = ".gitignore:1:one", .excluded = true },
        .{ .text = mark ++ "one\ntwo\n", .path = mark ++ "one", .want = null, .excluded = false },
        .{ .text = mark ++ "one\ntwo\n", .path = "two", .want = ".gitignore:2:two", .excluded = true },
        // Only at the very start: a mark further on is part of its pattern.
        .{ .text = "one\n" ++ mark ++ "two\n", .path = "two", .want = null, .excluded = false },
        .{ .text = "one\n" ++ mark ++ "two\n", .path = mark ++ "two", .want = ".gitignore:2:" ++ mark ++ "two", .excluded = true },
        .{ .text = "a" ++ mark ++ "b\n", .path = "ab", .want = null, .excluded = false },
        .{ .text = "a" ++ mark ++ "b\n", .path = "a" ++ mark ++ "b", .want = ".gitignore:1:a" ++ mark ++ "b", .excluded = true },
        // Only once.
        .{ .text = mark ++ mark ++ "one\n", .path = "one", .want = null, .excluded = false },
        .{ .text = mark ++ mark ++ "one\n", .path = mark ++ "one", .want = ".gitignore:1:" ++ mark ++ "one", .excluded = true },
        // The line after it is read as any other: a comment, a negation.
        .{ .text = mark ++ "#c\ntwo\n", .path = mark ++ "#c", .want = null, .excluded = false },
        .{ .text = mark ++ "#c\ntwo\n", .path = "two", .want = ".gitignore:2:two", .excluded = true },
        .{ .text = mark ++ "!keep\n", .path = "keep", .want = ".gitignore:1:!keep", .excluded = false },
        .{ .text = mark ++ "!keep\n", .path = mark ++ "!keep", .want = null, .excluded = false },
    }) |case| {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try write(io, tmp.dir, ".gitignore", case.text);
        var c: ignore.Checker = .init(.init(gpa, .{}), tmp.dir);
        defer c.deinit();
        errdefer std.debug.print("text {s}\n", .{case.text});
        try expectOrigin(&c, case.path, .file, case.want, case.excluded);
    }
    // A file that is only a mark has no pattern, so it makes no level.
    for ([_][]const u8{ mark, mark ++ "\n" }) |text| {
        var s: ignore.Stack = .init(gpa, .{});
        defer s.deinit();
        try s.addText(text, .{ .group = .directory, .source = ".gitignore" });
        try expect.equal(0, s.levels.items.len);
        try std.testing.expect(!s.match(mark, .file).excluded);
    }
}

test "a byte order mark is passed over in every rule file, and kept in a caller's pattern" {
    const mark = "\xEF\xBB\xBF";
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "global-excludes", mark ++ "globalone\n");
    try write(io, tmp.dir, ".git/info/exclude", mark ++ "per-repo\n");
    try write(io, tmp.dir, ".gitignore", mark ++ "one\n");
    try write(io, tmp.dir, "a/.ignore", mark ++ "two\n");
    var stack: ignore.Stack = .init(gpa, .{ .file_names = &.{ ".gitignore", ".ignore" } });
    {
        errdefer stack.deinit();
        try stack.addFile(io, tmp.dir, "global-excludes", .{ .group = .file, .source = "global-excludes" }, .follow);
        try stack.addFile(io, tmp.dir, ".git/info/exclude", .{ .group = .file, .source = ".git/info/exclude" }, .follow);
        try stack.addPatterns(&.{mark ++ "given"}, .{ .group = .command_line, .source = "--exclude" });
    }
    var c: ignore.Checker = .init(stack, tmp.dir);
    defer c.deinit();
    try expectOrigin(&c, "globalone", .file, "global-excludes:1:globalone", true);
    try expectOrigin(&c, "per-repo", .file, ".git/info/exclude:1:per-repo", true);
    try expectOrigin(&c, "one", .file, ".gitignore:1:one", true);
    try expectOrigin(&c, "a/two", .file, "a/.ignore:1:two", true);
    try expectOrigin(&c, "given", .file, null, false);
    try expectOrigin(&c, mark ++ "given", .file, "--exclude:1:" ++ mark ++ "given", true);
}

test "a file whose level runs out of memory is freed once, whichever allocation fails" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, ".gitignore", "*.log\nbuild/\n!keep.log\n");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        var stack: ignore.Stack = .init(failing.allocator(), .{});
        defer stack.deinit();
        stack.addDirectory(io, tmp.dir, "") catch |err| {
            try expect.equal(error.OutOfMemory, err);
            continue;
        };
        if (!failing.has_induced_failure) break;
    }
}
