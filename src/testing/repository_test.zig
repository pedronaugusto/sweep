//! A repository's ignore rules, found and ranked as gitignore(5) and
//! gitrepository-layout(5) say. The trees hold what `git init` and `git
//! worktree add` make, no more than is read.
const std = @import("std");
const shakedown = @import("shakedown");
const ignore = @import("../ignore.zig");
const walking = @import("../walk.zig");
const expect = shakedown.expect;
const Io = std.Io;
const gpa = std.testing.allocator;

fn write(io: Io, dir: Io.Dir, path: []const u8, data: []const u8) !void {
    if (Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn initGit(io: Io, dir: Io.Dir, comptime git: []const u8) !void {
    try write(io, dir, git ++ "/HEAD", "ref: refs/heads/main\n");
    try dir.createDirPath(io, git ++ "/objects");
    try dir.createDirPath(io, git ++ "/refs");
}

/// The answer for `path` in the directory the stack was made for: `source:line`, `.git` for the
/// repository's own, `-` for no line.
fn expectMatch(c: *ignore.Checker, path: []const u8, excluded: bool, want: []const u8) !void {
    errdefer std.debug.print("path {s}\n", .{path});
    const m = try c.match(std.testing.io, path, .file);
    var buffer: [256]u8 = undefined;
    const got = if (m.by) |by| try std.mem.print(&buffer, "{s}:{d}", .{ by.source, by.line }) else if (m.excluded) ".git" else "-";
    try std.testing.expectEqualStrings(want, got);
    try expect.equal(excluded, m.excluded);
}

fn open(io: Io, dir: Io.Dir, path: []const u8) !Io.Dir {
    return dir.openDir(io, path, .{ .iterate = true });
}

/// r is a repository, home the user's directory.
fn sample(io: Io, dir: Io.Dir) !void {
    try initGit(io, dir, "r/.git");
    try write(io, dir, "home/.config/git/ignore", "*.global\n*.both\n*.kept\n");
    try write(io, dir, "r/.git/info/exclude", "*.info\n!*.both\n");
    try write(io, dir, "r/.gitignore", "*.top\nout/\n");
    try write(io, dir, "r/a/.gitignore", "!keep.top\n/only\n");
    try write(io, dir, "r/a/b/.gitignore", "*.deep\n!x.kept\n");
}

test "from a directory below the top: every file above it, in git's order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const home = try std.mem.concat(gpa, u8, &.{ base, "/home" });
    defer gpa.free(home);
    const global = try std.mem.concat(gpa, u8, &.{ home, "/.config/git/ignore:1" });
    defer gpa.free(global);
    const dir = try open(io, tmp.dir, "r/a/b");
    defer dir.close(io);
    var c: ignore.Checker = .init((try ignore.Stack.initRepository(gpa, io, dir, .{ .home = home }, .{})).?, dir);
    defer c.deinit();
    try expectMatch(&c, "x.global", true, global);
    // info/exclude is read after the global file, so it wins.
    try expectMatch(&c, "x.both", false, ".git/info/exclude:2");
    try expectMatch(&c, "x.info", true, ".git/info/exclude:1");
    try expectMatch(&c, "x.top", true, ".gitignore:1");
    try expectMatch(&c, "keep.top", false, "a/.gitignore:1");
    // `/only` is anchored to `a`, and this is `a/b/only`.
    try expectMatch(&c, "only", false, "-");
    try expectMatch(&c, "x.deep", true, "a/b/.gitignore:1");
    try expectMatch(&c, "x.kept", false, "a/b/.gitignore:2");
    try expectMatch(&c, "out/x", true, ".gitignore:2");
    try expectMatch(&c, "sub/.git", true, ".git");
    try expectMatch(&c, "sub/.git/config", true, ".git");
    try expectMatch(&c, "x.c", false, "-");
    // A command line's patterns win over all of them.
    try c.stack.addPatterns(&.{"!x.top"}, .{ .group = .command_line, .source = "--exclude" });
    try expectMatch(&c, "x.top", false, "--exclude:1");
}

test "a walk of a directory in a repository returns what git lists there" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    for ([_][]const u8{ "r/a/x.top", "r/a/keep.top", "r/a/only", "r/a/b/only", "r/a/b/y.deep", "r/a/out/z", "r/a/sub/.git", "r/a/sub/f" }) |path| try write(io, tmp.dir, path, "");
    const want = [_][]const u8{ ".gitignore", "b/.gitignore", "b/only", "keep.top", "sub/f" };
    const a = try open(io, tmp.dir, "r/a");
    defer a.close(io);
    for ([_]bool{ false, true }) |follow| {
        var stack = (try ignore.Stack.initRepository(gpa, io, a, .{}, .{})).?;
        defer stack.deinit();
        var paths = try walking.expand(gpa, io, a, .everything, .{ .ignore = &stack, .files_only = true, .order = .lexical, .follow_symlinks = follow });
        defer paths.deinit();
        try expect.equal(want.len, paths.items().len);
        for (want, paths.items()) |path, entry| try std.testing.expectEqualStrings(path, entry.path);
    }
    // From the top, `.git` is no entry of the work tree.
    const top = try open(io, tmp.dir, "r");
    defer top.close(io);
    var stack = (try ignore.Stack.initRepository(gpa, io, top, .{}, .{})).?;
    defer stack.deinit();
    var paths = try walking.expand(gpa, io, top, .everything, .{ .ignore = &stack, .order = .lexical, .depth = .{ .greatest = 1 } });
    defer paths.deinit();
    try expect.equal(@as(usize, 2), paths.items().len);
    try std.testing.expectEqualStrings(".gitignore", paths.items()[0].path);
    try std.testing.expectEqualStrings("a", paths.items()[1].path);
}

test "a walk that starts in an excluded directory returns nothing, and its files are unread" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    try write(io, tmp.dir, "r/out/in/f", "");
    try write(io, tmp.dir, "r/out/.gitignore", "!*\n");
    const dir = try open(io, tmp.dir, "r/out/in");
    defer dir.close(io);
    var stack = (try ignore.Stack.initRepository(gpa, io, dir, .{}, .{})).?;
    defer stack.deinit();
    var paths = try walking.expand(gpa, io, dir, .everything, .{ .ignore = &stack });
    defer paths.deinit();
    try expect.equal(@as(usize, 0), paths.items().len);
    var c: ignore.Checker = .init((try ignore.Stack.initRepository(gpa, io, dir, .{}, .{})).?, dir);
    defer c.deinit();
    try expectMatch(&c, "f", true, ".gitignore:2");
}

test "a linked work tree reads the common directory's exclude and configuration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGit(io, tmp.dir, "main/.git");
    try write(io, tmp.dir, "main/.git/info/exclude", "*.info\n");
    try write(io, tmp.dir, "main/.git/config", "[core]\n\texcludesFile = ignored-by-main\n\tignoreCase = true\n[extensions]\n\tworktreeConfig = true\n");
    try write(io, tmp.dir, "main/.git/worktrees/w/HEAD", "ref: refs/heads/w\n");
    try write(io, tmp.dir, "main/.git/worktrees/w/commondir", "../..\n");
    try write(io, tmp.dir, "main/.git/worktrees/w/config.worktree", "[core]\n\texcludesFile = own-excludes\n");
    try write(io, tmp.dir, "w/.git", "gitdir: ../main/.git/worktrees/w\n");
    try write(io, tmp.dir, "w/own-excludes", "*.own\n");
    try tmp.dir.createDirPath(io, "w/sub");
    const dir = try open(io, tmp.dir, "w/sub");
    defer dir.close(io);
    var c: ignore.Checker = .init((try ignore.Stack.initRepository(gpa, io, dir, .{}, .{})).?, dir);
    defer c.deinit();
    try expectMatch(&c, "a.own", true, "own-excludes:1");
    // `core.ignoreCase`, of `.git` too.
    try expectMatch(&c, "a.INFO", true, "../main/.git/worktrees/w/../../info/exclude:1");
    try expectMatch(&c, ".GIT", true, ".git");
}

test "a work tree's own configuration is read where the repository's says so, and no other file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGit(io, tmp.dir, "r/.git");
    const extension = "[extensions]\nworktreeConfig = true\n";
    try write(io, tmp.dir, "home/.gitconfig", extension);
    try write(io, tmp.dir, "r/.git/more", extension);
    try write(io, tmp.dir, "r/.git/config.worktree", "[core]\nexcludesFile = mine\n");
    try write(io, tmp.dir, "r/mine", "*.mine\n");
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const home = try std.mem.concat(gpa, u8, &.{ base, "/home" });
    defer gpa.free(home);
    const top = try open(io, tmp.dir, "r");
    defer top.close(io);
    for ([_]struct { []const u8, bool }{ .{ "", false }, .{ "[include]\npath = more\n", false }, .{ extension, true } }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try write(io, tmp.dir, "r/.git/config", case[0]);
        var stack = (try ignore.Stack.initRepository(gpa, io, top, .{ .home = home }, .{})).?;
        defer stack.deinit();
        try expect.equal(case[1], stack.match("x.mine", .file).excluded);
    }
}

test "a .git that is no repository is passed over, and a file that names none is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    try tmp.dir.createDirPath(io, "r/a/.git");
    const a = try open(io, tmp.dir, "r/a");
    defer a.close(io);
    {
        var stack = (try ignore.Stack.initRepository(gpa, io, a, .{}, .{})).?;
        defer stack.deinit();
        try expect.equal(true, stack.match("a/x.top", .file).excluded);
    }
    try tmp.dir.deleteDir(io, "r/a/.git");
    for ([_][]const u8{ "", "gitdir: ", "gitdir: nowhere\n", "../.git\n" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try write(io, tmp.dir, "r/a/.git", text);
        try expect.failure(error.InvalidGitFile, ignore.Stack.initRepository(gpa, io, a, .{}, .{}));
    }
}

test "a .git that may not be looked into is passed over, and a HEAD that is a link is one" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    try initGit(io, tmp.dir, "r/a/.git");
    const a = try open(io, tmp.dir, "r/a");
    defer a.close(io);
    {
        // `.git` is there, and its `HEAD` may not be asked for.
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 2 } }, .fault = .{ .fail = error.AccessDenied } }} });
        defer fault.deinit();
        var stack = (try ignore.Stack.initRepository(gpa, fault.io(), a, .{}, .{})).?;
        defer stack.deinit();
        try expect.equal(true, stack.match("a/x.top", .file).excluded);
    }
    // The branch it leads to has no commit.
    try tmp.dir.deleteFile(io, "r/a/.git/HEAD");
    try tmp.dir.symLink(io, "refs/heads/main", "r/a/.git/HEAD", .{});
    var stack = (try ignore.Stack.initRepository(gpa, io, a, .{}, .{})).?;
    defer stack.deinit();
    try expect.equal(false, stack.match("x.top", .file).excluded);
}

test "the caller's word on the global file goes before the configuration's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    // Not even one that could not be resolved is asked then.
    try write(io, tmp.dir, "r/.git/config", "[core]\nexcludesFile = ~/x\n");
    try write(io, tmp.dir, "r/mine", "*.mine\n");
    const top = try open(io, tmp.dir, "r");
    defer top.close(io);
    try expect.failure(error.UnresolvedGitPath, ignore.Stack.initRepository(gpa, io, top, .{}, .{}));
    var stack = (try ignore.Stack.initRepository(gpa, io, top, .{ .excludes_file = "mine" }, .{})).?;
    defer stack.deinit();
    try std.testing.expectEqualStrings("mine", stack.match("x.mine", .file).by.?.source);
    var none = (try ignore.Stack.initRepository(gpa, io, top, .{ .excludes_file = "" }, .{})).?;
    defer none.deinit();
    try expect.equal(false, none.match("x.mine", .file).excluded);
}

test "a global file named as optional goes for unset where it is absent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const home = try std.mem.concat(gpa, u8, &.{ base, "/home" });
    defer gpa.free(home);
    try write(io, tmp.dir, "r/.git/config", "[core]\nexcludesFile = other\nexcludesFile = :(optional)mine\n");
    try write(io, tmp.dir, "r/other", "*.other\n");
    // From below the top, which the path is relative to.
    const dir = try open(io, tmp.dir, "r/a");
    defer dir.close(io);
    for ([_]bool{ false, true }) |there| {
        if (there) try write(io, tmp.dir, "r/mine", "*.mine\n");
        var stack = (try ignore.Stack.initRepository(gpa, io, dir, .{ .home = home }, .{})).?;
        defer stack.deinit();
        try expect.equal(there, stack.match("x.mine", .file).excluded);
        // The default in its place, and not what was named before it.
        try expect.equal(!there, stack.match("x.global", .file).excluded);
        try expect.equal(false, stack.match("x.other", .file).excluded);
    }
}

test "a configuration's files are read in git's order, the later winning" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGit(io, tmp.dir, "r/.git");
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const system_config = try std.mem.concat(gpa, u8, &.{ base, "/system" });
    defer gpa.free(system_config);
    const config_home = try std.mem.concat(gpa, u8, &.{ base, "/xdg" });
    defer gpa.free(config_home);
    const top = try open(io, tmp.dir, "r");
    defer top.close(io);
    // Each file, once it is there, is asked before those written so far.
    for ([_][2][]const u8{ .{ "xdg/git/ignore", "" }, .{ "system", "system" }, .{ "xdg/git/config", "xdg" }, .{ "home", "home" }, .{ "r/.git/config", "own" } }, 0..) |file, i| {
        var home_buffer: [64]u8 = undefined;
        const data = if (i == 0) "*.x\n" else try std.mem.print(&home_buffer, "[core]\nexcludesFile = {s}\n", .{file[1]});
        const path = if (i == 3) "me/.gitconfig" else file[0];
        try write(io, tmp.dir, path, data);
        if (i > 0) {
            var name: [64]u8 = undefined;
            try write(io, tmp.dir, try std.mem.print(&name, "r/{s}", .{file[1]}), "*.x\n");
        }
        const home = try std.mem.concat(gpa, u8, &.{ base, "/me" });
        defer gpa.free(home);
        var stack = (try ignore.Stack.initRepository(gpa, io, top, .{ .home = home, .config_home = config_home, .system_config = system_config }, .{})).?;
        defer stack.deinit();
        const source = stack.match("a.x", .file).by.?.source;
        try expect.equal(true, std.mem.endsWith(u8, source, if (i == 0) "/xdg/git/ignore" else file[1]));
    }
}

fn failing(gpa_: std.mem.Allocator, dir: Io.Dir, home: []const u8) !void {
    var stack = (try ignore.Stack.initRepository(gpa_, std.testing.io, dir, .{ .home = home }, .{})).?;
    defer stack.deinit();
    var paths = try walking.expand(gpa_, std.testing.io, dir, .everything, .{ .ignore = &stack });
    defer paths.deinit();
}

test "every allocation in finding a repository can fail" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try sample(io, tmp.dir);
    try write(io, tmp.dir, "home/.gitconfig", "[include]\npath = more\n[core]\nexcludesFile = ~/.config/git/ignore\n");
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const home = try std.mem.concat(gpa, u8, &.{ base, "/home" });
    defer gpa.free(home);
    const dir = try open(io, tmp.dir, "r/a/b");
    defer dir.close(io);
    var allocator: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(allocator.allocator(), failing, .{ dir, home });
}
