//! A walk on several tasks against the depth-first walk of the same tree with
//! the same options: the same entries, each once, in the order promised.
const std = @import("std");
const shakedown = @import("shakedown");
const walking = @import("../walk.zig");
const ignore = @import("../ignore.zig");
const glob = @import("../glob.zig");
const expect = shakedown.expect;
const Io = std.Io;
const Walk = walking.Walk;
const Parallel = walking.Parallel;
const gpa = std.testing.allocator;

/// Three levels of five directories, four files in each: 155 directories, 624
/// files. In every other directory an ignore file leaves two names out.
fn tree(io: Io, dir: Io.Dir) !void {
    var first: [8]u8 = undefined;
    var second: [16]u8 = undefined;
    var third: [24]u8 = undefined;
    try fill(io, dir, "", 0);
    for (0..5) |a| {
        const one = try std.mem.print(&first, "d{d}/", .{a});
        try fill(io, dir, one, a);
        for (0..5) |b| {
            const two = try std.mem.print(&second, "{s}d{d}/", .{ one, b });
            try fill(io, dir, two, b);
            for (0..5) |c| try fill(io, dir, try std.mem.print(&third, "{s}d{d}/", .{ two, c }), c);
        }
    }
}

const directories = 5 + 25 + 125;
const files = 4 * (1 + directories);

fn fill(io: Io, dir: Io.Dir, path: []const u8, number: usize) !void {
    if (path.len > 0) try dir.createDirPath(io, path[0 .. path.len - 1]);
    var buffer: [40]u8 = undefined;
    for ([_][]const u8{ "a.c", "b.h", "c.o" }) |name| try dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, "{s}{s}", .{ path, name }), .data = "" });
    // One that ends in nothing where the number is odd: it changes no rule.
    try dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, "{s}.gitignore", .{path}), .data = if (number % 2 == 0) "/c.o\n/d3/\n" else "\n" });
}

const Way = struct { tasks: u16 = 4, max_open: usize = 64, waiting_entries: usize = 1 << 20, waiting_directories: usize = 1 << 20 };

const ways = [_]Way{
    .{},
    .{ .tasks = 1 },
    .{ .tasks = 0 },
    // Everything but the first directory is opened again from it.
    .{ .max_open = 0 },
    .{ .max_open = 2, .tasks = 8 },
    // Tasks wait for the caller at every batch, and walk what they find.
    .{ .waiting_entries = 1, .waiting_directories = 1 },
    .{ .waiting_entries = 0, .waiting_directories = 0, .max_open = 1 },
};

fn optionsOf(way: Way, walk: Walk.Options) Parallel.Options {
    return .{ .walk = walk, .tasks = way.tasks, .max_open = way.max_open, .waiting_entries = .fromRaw(way.waiting_entries), .waiting_directories = .fromRaw(way.waiting_directories) };
}

/// Every entry of a walk on tasks, in the order it came.
fn collect(io: Io, dir: Io.Dir, matcher: walking.Matcher, options: Parallel.Options) !walking.Paths {
    var paths: walking.Paths = .{ .gpa = gpa };
    errdefer paths.deinit();
    var walk = try Parallel.open(gpa, io, dir, matcher, options);
    defer walk.deinit(io);
    while (try walk.next(io)) |entry| try paths.add(entry);
    try expect.equal(@as(?Walk.Entry, null), try walk.next(io));
    return paths;
}

fn expectSame(want: *const walking.Paths, got: *const walking.Paths) !void {
    for (want.items()[0..@min(want.items().len, got.items().len)], got.items()[0..@min(want.items().len, got.items().len)]) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try expect.equal(a.kind, b.kind);
        try expect.equal(a.file_kind, b.file_kind);
        try expect.equal(a.link, b.link);
        try expect.equal(a.depth, b.depth);
    }
    try expect.equal(want.items().len, got.items().len);
}

/// Each directory before what is below it, or after it.
fn expectOrder(paths: *const walking.Paths, contents_first: bool) !void {
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(gpa);
    for (paths.items(), 0..) |entry, i| try seen.put(gpa, entry.path, i);
    for (paths.items(), 0..) |entry, i| {
        const parent = seen.get(Io.Dir.path.dirnamePosix(entry.path) orelse continue) orelse continue;
        errdefer std.debug.print("{s}\n", .{entry.path});
        try expect.equal(contents_first, i < parent);
    }
}

test "a walk on tasks returns what the depth-first walk does, however little it may hold" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var pattern: glob.Pattern = try .compile(gpa, "d1/**/*.{c,h}", .{ .syntax = .glob });
    defer pattern.deinit();
    // Through `..`, from a directory opened again.
    var back: glob.Pattern = try .compile(gpa, "*/d2/../d1/*.c", .{});
    defer back.deinit();
    var builder: glob.Set.Builder = .init(gpa);
    defer builder.deinit();
    _ = try builder.add("**/d4/*.o", .{});
    _ = try builder.add("d0/**", .{});
    var set = try builder.build();
    defer set.deinit();
    var cache: glob.Set.Cache = try .init(gpa, &set, .{});
    defer cache.deinit();
    for ([_]walking.Matcher{ .everything, .{ .pattern = &pattern }, .{ .pattern = &back }, .{ .set = .{ .set = &set, .cache = &cache } } }) |matcher| {
        for ([_]Walk.Options{ .{}, .{ .contents_first = true }, .{ .files_only = true, .depth = .{ .least = 2, .greatest = 3 } }, .{ .follow_symlinks = true } }) |plain| {
            for ([_]bool{ false, true }) |ignoring| {
                var stack: ignore.Stack = .init(gpa, .{});
                defer stack.deinit();
                // A level of the caller's, for the tasks to borrow.
                try stack.addPatterns(&.{"b.h"}, .{ .group = .command_line, .source = "--exclude" });
                var walk = plain;
                if (ignoring) walk.ignore = &stack;
                const before = stack.mark();
                var want = try walking.expand(gpa, io, tmp.dir, matcher, walk);
                defer want.deinit();
                want.sort(false);
                for (ways) |way| {
                    errdefer std.debug.print("{t} {any} {}\n", .{ matcher, way, ignoring });
                    var got = try collect(io, tmp.dir, matcher, optionsOf(way, walk));
                    defer got.deinit();
                    try expectOrder(&got, walk.contents_first);
                    got.sort(false);
                    try expectSame(&want, &got);
                    try expect.equal(before, stack.mark());
                }
            }
        }
    }
}

test "links in a circle are entered as often as the depth-first walk enters them" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a/in", "b/in" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][2][]const u8{ .{ "../b", "a/other" }, .{ "../a", "b/other" }, .{ "../..", "a/in/top" }, .{ ".", "b/in/self" }, .{ "around", "around" } }) |link| {
        try tmp.dir.symLink(io, link[0], link[1], .{ .is_directory = true });
    }
    for ([_]bool{ false, true }) |contents_first| {
        const walk: Walk.Options = .{ .follow_symlinks = true, .contents_first = contents_first };
        var want = try walking.expand(gpa, io, tmp.dir, .everything, walk);
        defer want.deinit();
        want.sort(false);
        // One round and no more: `a/other` is `b`, whose own `other` is `a` again.
        for (want.items()) |entry| try expect.equal(true, std.mem.count(u8, entry.path, "other") <= 2);
        for (ways) |way| {
            errdefer std.debug.print("{any}\n", .{way});
            var got = try collect(io, tmp.dir, .everything, optionsOf(way, walk));
            defer got.deinit();
            try expectOrder(&got, contents_first);
            got.sort(false);
            try expectSame(&want, &got);
        }
    }
}

test "every entry of the tree comes once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var got = try collect(io, tmp.dir, .everything, .{});
    defer got.deinit();
    try expect.equal(@as(usize, directories + files), got.items().len);
}

test "in lexical order a walk on tasks is the depth-first walk" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    for ([_]bool{ false, true }) |contents_first| {
        const walk: Walk.Options = .{ .order = .lexical, .contents_first = contents_first };
        var want = try walking.expand(gpa, io, tmp.dir, .everything, walk);
        defer want.deinit();
        for (ways) |way| {
            var got = try collect(io, tmp.dir, .everything, optionsOf(way, walk));
            defer got.deinit();
            try expectSame(&want, &got);
        }
    }
}

test "the names of one directory keep the order asked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    for (ways) |way| {
        var got = try collect(io, tmp.dir, .everything, optionsOf(way, .{ .order = .by_name }));
        defer got.deinit();
        var last: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer last.deinit(gpa);
        for (got.items()) |entry| {
            const held = try last.getOrPut(gpa, Io.Dir.path.dirnamePosix(entry.path) orelse "");
            if (held.found_existing) try expect.equal(true, std.mem.lessThan(u8, held.value_ptr.*, entry.name()));
            held.value_ptr.* = entry.name();
        }
    }
}

test "no more directories are open than the bound, the first and three a task" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    for ([_]Way{ .{ .max_open = 0, .tasks = 2 }, .{ .max_open = 3, .tasks = 3 } }) |way| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{});
        defer fault.deinit();
        var open: Watermark = .{ .fault = fault };
        var walk = try Parallel.open(gpa, fault.io(), tmp.dir, .everything, optionsOf(way, .{ .guide = .of(Watermark, &open, .{ .enter = Watermark.enter }) }));
        while (try walk.next(fault.io())) |_| {}
        walk.deinit(fault.io());
        try expect.equal(fault.count(.dirOpenDir), fault.count(.dirClose));
        try expect.equal(true, open.most.load(.monotonic) <= way.max_open + 1 + 3 * @as(u64, way.tasks));
    }
}

/// The most directories open whenever a guide is asked.
const Watermark = struct {
    fault: *shakedown.FaultIo,
    most: std.atomic.Value(u32) = .init(0),

    fn enter(w: *Watermark, _: Walk.Entry) bool {
        // Closed first: a directory closed between the two counts as open.
        const closed = w.fault.count(.dirClose);
        _ = w.most.fetchMax(@intCast(w.fault.count(.dirOpenDir) -| closed), .monotonic);
        return true;
    }
};

/// The directories opened. A call that a walk's end cancels opens none.
fn opened(fault: *shakedown.FaultIo) u64 {
    var number: u64 = 0;
    for (fault.trace().records()) |record| {
        if (record.event.call == .dirOpenDir and record.event.outcome == .ok) number += 1;
    }
    return number;
}

test "a walk left at any point ends its tasks and closes what they hold" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    for ([_]usize{ 0, 1, 7, 100 }) |taken| for (ways) |way| {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all });
        defer fault.deinit();
        var stack: ignore.Stack = .init(gpa, .{});
        defer stack.deinit();
        var walk = try Parallel.open(gpa, fault.io(), tmp.dir, .everything, optionsOf(way, .{ .ignore = &stack }));
        for (0..taken) |_| _ = try walk.next(fault.io());
        walk.deinit(fault.io());
        try expect.equal(opened(fault), fault.count(.dirClose));
        try expect.equal(true, stack.isEmpty());
    };
}

test "a cancel of one task is told to the caller, who would wait for it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 20 } }, .fault = .{ .fail = error.Canceled } }} });
    defer fault.deinit();
    var walk = try Parallel.open(gpa, fault.io(), tmp.dir, .everything, .{ .tasks = 2 });
    defer walk.deinit(fault.io());
    while (walk.next(fault.io())) |entry| {
        try expect.equal(true, entry != null);
    } else |err| try expect.equal(error.Canceled, err);
}

/// Counts what it is told, from any task.
const Told = struct {
    failures: std.atomic.Value(u32) = .init(0),
    entered: std.atomic.Value(u32) = .init(0),

    fn enter(told: *Told, directory: Walk.Entry) bool {
        _ = told.entered.fetchAdd(1, .monotonic);
        return !std.mem.eql(u8, directory.name(), "d4");
    }

    fn failed(told: *Told, failure: Walk.Failure) Walk.OnFailure {
        if (failure.err == error.AccessDenied and failure.path.len > 0) _ = told.failures.fetchAdd(1, .monotonic);
        return .skip;
    }
};

test "a guide prunes and is told of failures from the tasks, and the rest is walked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    var told: Told = .{};
    const guide: Walk.Guide = .of(Told, &told, .{ .enter = Told.enter, .failed = Told.failed });
    {
        var want = try walking.expand(gpa, io, tmp.dir, .everything, .{ .guide = guide });
        defer want.deinit();
        want.sort(false);
        const asked = told.entered.swap(0, .monotonic);
        var got = try collect(io, tmp.dir, .everything, .{ .walk = .{ .guide = guide } });
        defer got.deinit();
        got.sort(false);
        try expectSame(&want, &got);
        try expect.equal(asked, told.entered.load(.monotonic));
    }
    // Three directories, whichever they are, cannot be opened.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 140 } }, .times = 3, .fault = .{ .fail = error.AccessDenied } }};
    const only: Walk.Guide = .of(Told, &told, .{ .failed = Told.failed });
    {
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer fault.deinit();
        var got = try collect(fault.io(), tmp.dir, .everything, .{ .walk = .{ .guide = only } });
        defer got.deinit();
        try expect.equal(@as(u32, 3), told.failures.load(.monotonic));
        // Each is still an entry.
        try expectOrder(&got, false);
    }
    // With no guide each is an error among the entries.
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer fault.deinit();
    var walk = try Parallel.open(gpa, fault.io(), tmp.dir, .everything, .{});
    defer walk.deinit(fault.io());
    var failures: usize = 0;
    while (true) {
        const entry = walk.next(fault.io()) catch |err| {
            try expect.equal(error.AccessDenied, err);
            failures += 1;
            continue;
        };
        if (entry == null) break;
    }
    try expect.equal(@as(usize, 3), failures);
}

test "where no task can be started the caller walks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .groupConcurrent, .n = 1 } }, .times = 0, .fault = .{ .fail = error.ConcurrencyUnavailable } }} });
    defer fault.deinit();
    var stack: ignore.Stack = .init(gpa, .{});
    defer stack.deinit();
    var want = try walking.expand(gpa, io, tmp.dir, .everything, .{ .order = .by_name, .ignore = &stack });
    defer want.deinit();
    var got = try collect(fault.io(), tmp.dir, .everything, .{ .walk = .{ .order = .by_name, .ignore = &stack } });
    defer got.deinit();
    // Not only the same entries: the same walk.
    try expectSame(&want, &got);
}

test "files a task skipped are listed in the caller's stack" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b/c" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "a/.gitignore", "b/c/.gitignore" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "too long a file\n" });
    var stack: ignore.Stack = .init(gpa, .{ .max_file = .fromRaw(4), .unreadable = .skip });
    defer stack.deinit();
    var got = try collect(io, tmp.dir, .everything, .{ .walk = .{ .ignore = &stack } });
    defer got.deinit();
    try expect.equal(@as(usize, 5), got.items().len);
    try expect.equal(@as(usize, 2), stack.skipped().len);
}

test "a task out of memory is told once, and nothing it held is lost to the allocator" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tree(io, tmp.dir);
    // The allocator is asked by one task and by the caller, so the n-th
    // allocation is not always the same one: every n is survived.
    var n: u32 = 0;
    while (n < 400) : (n += 7) {
        errdefer std.debug.print("allocation {d}\n", .{n});
        const fault = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .alloc, .n = n + 1 } }, .fault = .{ .fail = error.OutOfMemory } }} });
        defer fault.deinit();
        const failing = try fault.allocator(gpa);
        var stack: ignore.Stack = .init(failing, .{});
        defer stack.deinit();
        var walk = Parallel.open(failing, fault.io(), tmp.dir, .everything, .{ .tasks = 1, .walk = .{ .ignore = &stack, .contents_first = n % 2 == 0 } }) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            continue;
        };
        defer walk.deinit(fault.io());
        var told: usize = 0;
        while (true) {
            const entry = walk.next(fault.io()) catch |err| {
                try expect.equal(error.OutOfMemory, err);
                told += 1;
                continue;
            };
            if (entry == null) break;
        }
        try expect.equal(true, told <= 1);
    }
}
