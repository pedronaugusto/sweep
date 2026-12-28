//! git's configuration files as `config.c` reads them. The files and what
//! they say are git-config(1)'s, "Syntax" and "Includes", and
//! t1300-config.sh's.
const std = @import("std");
const shakedown = @import("shakedown");
const gitconfig = @import("../gitconfig.zig");
const expect = shakedown.expect;
const Io = std.Io;
const gpa = std.testing.allocator;

fn reader(io: Io, dir: Io.Dir, home: ?[]const u8) gitconfig.Reader {
    return .{ .gpa = gpa, .io = io, .dir = .of(dir), .max = .fromRaw(1 << 16), .home = home };
}

/// What `text` says `core.excludesFile` is, resolved with the home `/home/me`.
fn expectExcludes(io: Io, dir: Io.Dir, text: []const u8, want: ?[]const u8) !void {
    errdefer std.debug.print("{s}\n", .{text});
    try dir.writeFile(io, .{ .sub_path = "config", .data = text });
    var r = reader(io, dir, "/home/me");
    defer r.deinit();
    try r.read("config", .fail);
    const got = try r.excludesFile();
    defer if (got) |path| gpa.free(path);
    if (want) |path| return std.testing.expectEqualStrings(path, got orelse return error.TestExpectedPath);
    try expect.equal(true, got == null);
}

test "a value's spaces, quotes, escapes, comments and continued lines" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "[core]\n\texcludesFile = /a/b\n", "/a/b" },
        .{ "[core]\nexcludesFile=/a/b", "/a/b" },
        // Names of sections and settings are in any case.
        .{ "[CORE]\r\n  EXCLUDESFILE = /a/b  \r\n", "/a/b" },
        .{ "\xEF\xBB\xBF[core] excludesfile = /a/b # why\n", "/a/b" },
        .{ "[core]\nexcludesfile = /a b ; why\n", "/a b" },
        .{ "[core]\nexcludesfile = \" /a # b \"  \n", " /a # b " },
        .{ "[core]\nexcludesfile = /a\\\\b\\\"c\\td\n", "/a\\b\"c\td" },
        .{ "[core]\nexcludesfile = /a/\\\nb\n", "/a/b" },
        .{ "[core]\nexcludesfile = /a\\", "/a" },
        .{ "[core]\nexcludesfile =\n", "" },
        // The last one said holds.
        .{ "[core]\nexcludesfile = /a\n[core]\nexcludesfile = /b\n", "/b" },
        .{ "[core]\nexcludesfile = ~/ignore\n", "/home/me/ignore" },
        .{ "[core]\nexcludesfile = :(optional)~/ignore\n", "/home/me/ignore" },
        // Another section, a subsection and another name say nothing of it.
        .{ "[user]\nexcludesfile = /a\n[core \"x \\\"]\"]\nexcludesfile = /b\n[core]\nexcludes = /c\n; excludesfile = /d\n", null },
        .{ "[core.x]\nexcludesfile = /b\n", null },
        .{ "", null },
    }) |case| try expectExcludes(io, tmp.dir, case[0], case[1]);
}

test "what git refuses to read is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{
        "[core\n",
        "[core",
        "[core x]\n",
        "[core \"x]\n",
        "[core \"x\" ]\n",
        "[co_re]\n",
        "[core]\n1excludesfile = /a\n",
        "[core]\nexcludesfile /a\n",
        "[core]\nexcludesfile = \"/a\n",
        "[core]\nexcludesfile = /a\\x\n",
        "[core]\nexcludesfile\n",
        "[core]\nignorecase = perhaps\n",
        "[include]\npath\n",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = text });
        var r = reader(io, tmp.dir, null);
        defer r.deinit();
        try expect.failure(error.InvalidGitConfig, r.read("config", .fail));
    }
}

test "a path only git or the caller can resolve is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "~/x", null }, .{ "~other/x", "/home/me" }, .{ "%(prefix)/x", "/home/me" } }) |case| {
        var buffer: [64]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = try std.mem.print(&buffer, "[core]\nexcludesfile = {s}\n", .{case[0]}) });
        var r = reader(io, tmp.dir, case[1]);
        defer r.deinit();
        // Refused once it is asked, not for standing there.
        try r.read("config", .fail);
        try expect.failure(error.UnresolvedGitPath, r.excludesFile());
    }
}

test "booleans in git's spellings" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, bool }{
        .{ "ignorecase", true },          .{ "ignorecase = TRUE", true }, .{ "ignorecase = yes", true },  .{ "ignorecase = on", true },
        .{ "ignorecase = 1", true },      .{ "ignorecase = 2k", true },   .{ "ignorecase = -1", true },   .{ "ignorecase =", false },
        .{ "ignorecase = false", false }, .{ "ignorecase = No", false },  .{ "ignorecase = off", false }, .{ "ignorecase = 0", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var buffer: [64]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = try std.mem.print(&buffer, "[core]\n{s}\n", .{case[0]}) });
        var r = reader(io, tmp.dir, null);
        defer r.deinit();
        try r.read("config", .fail);
        try expect.equal(case[1], r.settings.ignore_case);
    }
}

test "an included file is read where it is named, relative to the file that names it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub/more");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/config", .data = "[core]\nexcludesfile = /first\n[include]\npath = more/a\npath = missing\n[includeIf \"gitdir:/\"]\npath = more/never\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/more/a", .data = "[include]\npath = ../b\n[core]\nignorecase = true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b", .data = "[core]\nexcludesfile = /second\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/more/never", .data = "[core]\nexcludesfile = /never\n" });
    var r = reader(io, tmp.dir, null);
    defer r.deinit();
    try r.read("sub/config", .fail);
    try std.testing.expectEqualStrings("/second", r.settings.excludes_file.?);
    try expect.equal(true, r.settings.ignore_case);
}

test "files that include one another without end are refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "loop", .data = "[include]\npath = loop\n" });
    // Few files, none deep enough to be refused for it, and 2^9 readings.
    for (0..9) |i| {
        var name: [8]u8 = undefined;
        var text: [64]u8 = undefined;
        try tmp.dir.writeFile(io, .{
            .sub_path = try std.mem.print(&name, "wide{d}", .{i}),
            .data = try std.mem.print(&text, "[include]\npath = wide{d}\npath = wide{d}\n", .{ i + 1, i + 1 }),
        });
    }
    for ([_][]const u8{ "loop", "wide0" }) |path| {
        var r = reader(io, tmp.dir, null);
        defer r.deinit();
        try expect.failure(error.InvalidGitConfig, r.read(path, .fail));
    }
}

test "a file past the limit is refused, and one that is absent says nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[core]\n" });
    var r = reader(io, tmp.dir, null);
    defer r.deinit();
    r.max = .fromRaw(3);
    try expect.failure(error.FileTooLarge, r.read("config", .fail));
    try r.read("none", .fail);
    try r.read("config/none", .fail);
}

test "a user's file that may not be read is passed over, a repository's is not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[core]\n" });
    for ([_]gitconfig.Unreadable{ .pass, .fail }) |unreadable| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } }} });
        defer fault.deinit();
        var r = reader(fault.io(), tmp.dir, null);
        defer r.deinit();
        if (unreadable == .pass) try r.read("config", .pass) else try expect.failure(error.AccessDenied, r.read("config", .fail));
    }
}
