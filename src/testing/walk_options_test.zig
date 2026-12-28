//! What a walk's options promise: depths, the caller's guide, what an entry
//! says, the order of siblings, contents before their folder, one file system.
const std = @import("std");
const shakedown = @import("shakedown");
const walking = @import("../walk.zig");
const ignore = @import("../ignore.zig");
const system = @import("../system.zig");
const Paths = @import("../walk/Paths.zig");
const expect = shakedown.expect;
const Io = std.Io;
const Walk = walking.Walk;
const gpa = std.testing.allocator;

/// a/b/c/deep, a/b/two, a/one, top, z/last
fn tree(io: Io, dir: Io.Dir) !void {
    for ([_][]const u8{ "a/b/c", "z" }) |path| try dir.createDirPath(io, path);
    for ([_][]const u8{ "a/b/c/deep", "a/b/two", "a/one", "top", "z/last" }) |path| try dir.writeFile(io, .{ .sub_path = path, .data = "" });
}

fn expectPaths(paths: *const walking.Paths, want: []const []const u8) !void {
    errdefer for (paths.items()) |entry| std.debug.print("  {s}\n", .{entry.path});
    try expect.equal(want.len, paths.items().len);
    for (paths.items(), want) |entry, path| try std.testing.expectEqualStrings(path, entry.path);
}

fn expectWalk(io: Io, dir: Io.Dir, options: Walk.Options, want: []const []const u8) !void {
    var paths = try walking.expand(gpa, io, dir, .everything, options);
    defer paths.deinit();
    try expectPaths(&paths, want);
}

test "a walk returns the depths asked, and opens no directory at the greatest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .depth = .{ .greatest = 1 } }, &.{ "a", "top", "z" });
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .depth = .{ .least = 2, .greatest = 3 } }, &.{ "a/b", "a/b/c", "a/b/two", "a/one", "z/last" });
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .depth = .{ .least = 4 } }, &.{"a/b/c/deep"});
    try expectWalk(io, tmp.dir, .{ .depth = .{ .greatest = 0 } }, &.{});
    try expectWalk(io, tmp.dir, .{ .depth = .{ .least = 3, .greatest = 2 } }, &.{});
    const fault = try shakedown.FaultIo.init(gpa, io, .{});
    defer fault.deinit();
    try expectWalk(fault.io(), tmp.dir, .{ .order = .lexical, .depth = .{ .greatest = 1 } }, &.{ "a", "top", "z" });
    // The directory given alone.
    try expect.equal(@as(u64, 1), fault.count(.dirOpenDir));
}

test "a depth counts the names of a pattern's base too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var p: @import("../glob.zig").Pattern = try .compile(gpa, "a/b/**", .{});
    defer p.deinit();
    for ([_]struct { usize, []const []const u8 }{
        .{ 2, &.{} },
        .{ 3, &.{ "a/b/c", "a/b/two" } },
        .{ 4, &.{ "a/b/c", "a/b/c/deep", "a/b/two" } },
    }) |case| {
        var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .order = .lexical, .depth = .{ .greatest = case[0] } });
        defer paths.deinit();
        try expectPaths(&paths, case[1]);
        for (paths.items()) |entry| try expect.equal(std.mem.countScalar(u8, entry.path, '/') + 1, entry.depth);
    }
}

test "an entry says what the file system says, and that its name is a link" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try tmp.dir.symLink(io, "top", "to-file", .{});
    try tmp.dir.symLink(io, "z", "to-dir", .{ .is_directory = true });
    const Want = struct { []const u8, @FieldType(Walk.Entry, "kind"), Io.File.Kind, bool };
    for ([_]struct { bool, []const Want }{
        .{ false, &.{ .{ "a", .dir, .directory, false }, .{ "to-dir", .file, .sym_link, true }, .{ "to-file", .file, .sym_link, true }, .{ "top", .file, .file, false }, .{ "z", .dir, .directory, false } } },
        .{ true, &.{ .{ "a", .dir, .directory, false }, .{ "to-dir", .dir, .directory, true }, .{ "to-file", .file, .file, true }, .{ "top", .file, .file, false }, .{ "z", .dir, .directory, false } } },
    }) |case| {
        var paths = try walking.expand(gpa, io, tmp.dir, .everything, .{ .order = .lexical, .follow_symlinks = case[0], .depth = .{ .greatest = 1 } });
        defer paths.deinit();
        try expect.equal(case[1].len, paths.items().len);
        for (paths.items(), case[1]) |entry, want| {
            try std.testing.expectEqualStrings(want[0], entry.path);
            try std.testing.expectEqualStrings(want[0], entry.name());
            try expect.equal(want[1], entry.kind);
            try expect.equal(want[2], entry.file_kind);
            try expect.equal(want[3], entry.link);
            try expect.equal(@as(usize, 1), entry.depth);
        }
    }
}

const Visitor = struct {
    /// Not entered.
    pruned: []const u8 = "",
    answer: Walk.OnFailure = .skip,
    asked: usize = 0,
    failures: usize = 0,
    path: [64]u8 = undefined,
    len: usize = 0,
    err: ?Walk.NextError = null,
    action: ?Walk.Failure.Action = null,

    fn enter(v: *Visitor, directory: Walk.Entry) bool {
        v.asked += 1;
        return !std.mem.eql(u8, directory.path, v.pruned);
    }

    fn failed(v: *Visitor, failure: Walk.Failure) Walk.OnFailure {
        v.failures += 1;
        v.len = @min(v.path.len, failure.path.len);
        @memcpy(v.path[0..v.len], failure.path[0..v.len]);
        v.err = failure.err;
        v.action = failure.action;
        return v.answer;
    }

    fn guide(v: *Visitor) Walk.Guide {
        return .of(Visitor, v, .{ .enter = enter, .failed = failed });
    }
};

test "a guide keeps a walk out of a directory, which is returned where it matches" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var visitor: Visitor = .{ .pruned = "a/b" };
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .guide = visitor.guide() }, &.{ "a", "a/b", "a/one", "top", "z", "z/last" });
    // a, a/b and z: each once, and none of what is not a directory.
    try expect.equal(@as(usize, 3), visitor.asked);
    // Asked of directories that match nothing themselves, and of a base.
    var p: @import("../glob.zig").Pattern = try .compile(gpa, "a/**/two", .{});
    defer p.deinit();
    for ([_]struct { []const u8, []const []const u8 }{ .{ "a", &.{} }, .{ "a/b", &.{} }, .{ "z", &.{"a/b/two"} } }) |case| {
        var other: Visitor = .{ .pruned = case[0] };
        var paths = try walking.expand(gpa, io, tmp.dir, .{ .pattern = &p }, .{ .guide = other.guide() });
        defer paths.deinit();
        try expectPaths(&paths, case[1]);
    }
}

test "a directory that cannot be opened is named to the guide, and the walk goes on" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    // The directory given, then `a` and `a/b` in the order of their names.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 3 } }, .fault = .{ .fail = error.AccessDenied } }};
    const all = [_][]const u8{ "a", "a/b", "a/one", "top", "z", "z/last" };
    {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer fault.deinit();
        var visitor: Visitor = .{};
        try expectWalk(fault.io(), tmp.dir, .{ .order = .by_name, .guide = visitor.guide() }, &all);
        try expect.equal(@as(usize, 1), visitor.failures);
        try std.testing.expectEqualStrings("a/b", visitor.path[0..visitor.len]);
        try expect.equal(@as(?Walk.NextError, error.AccessDenied), visitor.err);
        try expect.equal(@as(?Walk.Failure.Action, .open), visitor.action);
        try expect.equal(fault.count(.dirOpenDir), fault.count(.dirClose) + 1);
    }
    // With no guide, and with one that says so, the error is the call's. The
    // next goes on, the directory itself first.
    for ([_]bool{ false, true }) |guided| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer fault.deinit();
        var visitor: Visitor = .{ .answer = .fail };
        var walk = try Walk.open(gpa, fault.io(), tmp.dir, .everything, .{ .order = .by_name, .guide = if (guided) visitor.guide() else null });
        defer walk.deinit(fault.io());
        try std.testing.expectEqualStrings("a", (try walk.next(fault.io())).?.path);
        try expect.failure(error.AccessDenied, walk.next(fault.io()));
        for (all[1..]) |path| try std.testing.expectEqualStrings(path, (try walk.next(fault.io())).?.path);
        try expect.equal(@as(?Walk.Entry, null), try walk.next(fault.io()));
    }
}

test "a directory that cannot be read to its end is left, and never asked again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirRead, .n = 1 } }, .times = 0, .fault = .{ .fail = error.SystemResources } }};
    for ([_]Walk.Order{ .filesystem, .by_name, .lexical }) |order| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer fault.deinit();
        var walk = try Walk.open(gpa, fault.io(), tmp.dir, .everything, .{ .order = order });
        defer walk.deinit(fault.io());
        try expect.failure(error.SystemResources, walk.next(fault.io()));
        try expect.equal(@as(?Walk.Entry, null), try walk.next(fault.io()));
        try expect.equal(@as(u64, 1), fault.count(.dirRead));
    }
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer fault.deinit();
    var visitor: Visitor = .{};
    try expectWalk(fault.io(), tmp.dir, .{ .guide = visitor.guide() }, &.{});
    try expect.equal(@as(?Walk.Failure.Action, .read), visitor.action);
    try expect.equal(@as(usize, 0), visitor.len);
}

test "a directory whose ignore file cannot be read is named, and not entered" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/.gitignore", .data = "more than four bytes\n" });
    var stack: ignore.Stack = .init(gpa, .{ .max_file = .fromRaw(4) });
    defer stack.deinit();
    var visitor: Visitor = .{};
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .ignore = &stack, .guide = visitor.guide() }, &.{ "a", "a/b", "a/one", "top", "z", "z/last" });
    try std.testing.expectEqualStrings("a/b", visitor.path[0..visitor.len]);
    try expect.equal(@as(?Walk.NextError, error.FileTooLarge), visitor.err);
    try expect.equal(@as(?Walk.Failure.Action, .ignore_files), visitor.action);
}

test "memory and a cancel are about no path, and go past the guide" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 2 } }, .fault = .{ .fail = error.Canceled } }} });
    defer fault.deinit();
    var visitor: Visitor = .{};
    try expect.failure(error.Canceled, walking.expand(gpa, fault.io(), tmp.dir, .everything, .{ .guide = visitor.guide() }));
    try expect.equal(@as(usize, 0), visitor.failures);
}

fn backwards(a: Walk.Sibling, b: Walk.Sibling) bool {
    return std.mem.lessThan(u8, b.name, a.name);
}

fn directoriesLast(a: Walk.Sibling, b: Walk.Sibling) bool {
    if ((a.kind == .directory) != (b.kind == .directory)) return b.kind == .directory;
    return std.mem.lessThan(u8, a.name, b.name);
}

test "siblings come in the caller's order while the walk goes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try expectWalk(io, tmp.dir, .{ .order = .by_name }, &.{ "a", "a/b", "a/b/c", "a/b/c/deep", "a/b/two", "a/one", "top", "z", "z/last" });
    try expectWalk(io, tmp.dir, .{ .order = .{ .siblings = backwards } }, &.{ "z", "z/last", "top", "a", "a/one", "a/b", "a/b/two", "a/b/c", "a/b/c/deep" });
    try expectWalk(io, tmp.dir, .{ .order = .{ .siblings = directoriesLast } }, &.{ "top", "a", "a/one", "a/b", "a/b/two", "a/b/c", "a/b/c/deep", "z", "z/last" });
}

test "contents come before their folder, whose handle is closed by then" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const want = [_][]const u8{ "a/b/c/deep", "a/b/c", "a/b/two", "a/b", "a/one", "a", "top", "z/last", "z" };
    try expectWalk(io, tmp.dir, .{ .order = .by_name, .contents_first = true }, &want);
    try expectWalk(io, tmp.dir, .{ .order = .lexical, .contents_first = true }, &want);
    // So a caller may remove each as it comes.
    const fault = try shakedown.FaultIo.init(gpa, io, .{});
    defer fault.deinit();
    var walk = try Walk.open(gpa, fault.io(), tmp.dir, .everything, .{ .contents_first = true });
    defer walk.deinit(fault.io());
    while (try walk.next(fault.io())) |entry| {
        if (entry.kind != .dir) {
            try tmp.dir.deleteFile(io, entry.path);
            continue;
        }
        try expect.equal(fault.count(.dirOpenDir) - fault.count(.dirClose), entry.depth);
        try tmp.dir.deleteDir(io, entry.path);
    }
    try expectWalk(io, tmp.dir, .{}, &.{});
}

test "lexical order with contents first puts a folder where its contents end" {
    // `/` sorts after `-` and `.` and before a letter, so the names beside
    // `a` stand on both sides of what is below it.
    var paths: walking.Paths = .{ .gpa = gpa };
    defer paths.deinit();
    for ([_]struct { []const u8, @FieldType(Walk.Entry, "kind") }{
        .{ "a", .dir }, .{ "ab", .file }, .{ "a/x", .file }, .{ "a-", .file }, .{ "a/x/", .file }, .{ "a/\xff", .dir }, .{ "a/\xff/\xff", .file },
    }) |entry| try paths.add(.{ .path = entry[0], .kind = entry[1], .file_kind = .unknown, .link = false, .depth = 1 });
    paths.sort(true);
    try expectPaths(&paths, &.{ "a-", "a/x", "a/x/", "a/\xff/\xff", "a/\xff", "a", "ab" });
    paths.sort(false);
    try expectPaths(&paths, &.{ "a", "a-", "a/x", "a/x/", "a/\xff", "a/\xff/\xff", "ab" });
}

test "a walk of one file system enters what is on it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    // No test can mount: what is on one file system is walked whole, and the
    // numbers of two directories on it are equal.
    expectWalk(io, tmp.dir, .{ .order = .by_name, .same_file_system = true, .depth = .{ .greatest = 2 } }, &.{ "a", "a/b", "a/one", "top", "z", "z/last" }) catch |err| switch (err) {
        error.OperationUnsupported => return error.SkipZigTest,
        else => return err,
    };
    const inner = try tmp.dir.openDir(io, "a", .{ .iterate = true });
    defer inner.close(io);
    try expect.equal(try system.device(io, tmp.dir), try system.device(io, inner));
}

test "a name with a leading dot is hidden, whatever its attribute is asked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "z/.dot", .data = "" });
    try expectWalk(io, tmp.dir, .{ .order = .by_name, .hidden = false, .hidden_attribute = true, .depth = .{ .least = 2, .greatest = 2 } }, &.{ "a/b", "a/one", "z/last" });
    try expect.equal(false, try system.isHidden(io, tmp.dir, "top"));
    try expect.equal(false, try system.isHidden(io, tmp.dir, "no such name"));
}

fn everyOption(gpa_: std.mem.Allocator, dir: Io.Dir) !void {
    const io = std.testing.io;
    var stack: ignore.Stack = .init(gpa_, .{});
    defer stack.deinit();
    var visitor: Visitor = .{ .pruned = "z" };
    var paths = try walking.expand(gpa_, io, dir, .everything, .{ .order = .by_name, .contents_first = true, .follow_symlinks = true, .ignore = &stack, .guide = visitor.guide() });
    defer paths.deinit();
}

test "every allocation of a walk that sorts and returns contents first can fail" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var allocator: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(allocator.allocator(), everyOption, .{tmp.dir});
}

test "a walk out of memory goes on where it stood" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var walk = try Walk.open(failing.allocator(), io, tmp.dir, .everything, .{ .order = .by_name });
    defer walk.deinit(io);
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, walk.next(io));
    failing.fail_index = std.math.maxInt(usize);
    var count: usize = 0;
    while (try walk.next(io)) |_| count += 1;
    try expect.equal(@as(usize, 9), count);
}
