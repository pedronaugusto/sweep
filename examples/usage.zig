const std = @import("std");
const sweep = @import("sweep");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // --- README:usage ---
    // git's dialect: `*` stays in one component, `**/` spans any number.
    std.debug.assert(try sweep.match("src/**/*.zig", "src/a/b/c.zig", .{}));
    std.debug.assert(!try sweep.match("src/*.zig", "src/a/c.zig", .{}));
    // gitignore's rule for a pattern with no separator: any depth.
    std.debug.assert(try sweep.match("*.o", "build/x/y.o", .{ .anywhere = true }));
    // Braces and UTF-8 scalars in the glob dialect.
    std.debug.assert(try sweep.match("*.{c,h}", "main.h", .{ .syntax = .glob }));
    // --- README:usage ---
    try compiled(gpa);
    try ignore(gpa);
    try walking(gpa, init.io);
    try options(gpa, init.io, init.environ_map.get("HOME"));
}

/// The walk's other options, over a tree made for them.
fn options(gpa: std.mem.Allocator, io: std.Io, home: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, "sweep-usage");
    // A directory left behind is named, not fatal: the example has run.
    defer cwd.deleteTree(io, "sweep-usage") catch |err| std.log.warn("sweep-usage left behind: {t}", .{err});
    const dir = try cwd.createDirPathOpen(io, "sweep-usage", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    try dir.createDirPath(io, "node_modules/left");
    try dir.writeFile(io, .{ .sub_path = "main.zig", .data = "" });
    try guided(gpa, io, dir);
    try repository(gpa, io, dir, home);
    try parallel(gpa, io, dir);
}

fn compiled(gpa: std.mem.Allocator) !void {
    // --- README:pattern ---
    var pattern: sweep.Pattern = try .compile(gpa, "src/**/test_*.zig", .{});
    defer pattern.deinit();
    std.debug.assert(pattern.matches("src/net/test_io.zig"));
    // Walking: start at the literal base, enter only what can lead to a match.
    std.debug.assert(std.mem.eql(u8, pattern.base(), "src"));
    std.debug.assert(pattern.leadsTo("src/net"));
    std.debug.assert(!pattern.leadsTo("docs"));
    // Capture scratch is separate and reusable, with one cache per thread.
    var captures = try pattern.captureCache(gpa);
    defer captures.deinit();
    var out: [4]?sweep.Pattern.Capture = undefined;
    std.debug.assert(try pattern.captures(&captures, "src/net/test_io.zig", &out));
    // Captures include the globstar directory and the filename's star.
    // --- README:pattern ---
}

fn ignore(gpa: std.mem.Allocator) !void {
    // --- README:set ---
    const lines = [_][]const u8{ "*.log", "!keep.log", "build/" };
    var builder: sweep.Set.Builder = .init(gpa);
    defer builder.deinit();
    var negated: [lines.len]bool = undefined;
    for (lines) |line| {
        const parsed = sweep.gitignore.parseLine(line) orelse continue;
        negated[(try builder.add(parsed.pattern, parsed.entry)).raw()] = parsed.negated;
    }
    var set = try builder.build();
    defer set.deinit();
    // One cache per thread; queries allocate nothing.
    var cache: sweep.Set.Cache = try .init(gpa, &set, .{});
    defer cache.deinit();
    // The last matching line decides, and a negated line re-includes.
    const ignored = struct {
        fn f(s: *const sweep.Set, c: *sweep.Set.Cache, n: []const bool, path: []const u8, kind: sweep.Kind) bool {
            return if (s.last(c, path, kind)) |i| !n[i.raw()] else false;
        }
    }.f;
    std.debug.assert(ignored(&set, &cache, &negated, "x/debug.log", .file));
    std.debug.assert(!ignored(&set, &cache, &negated, "x/keep.log", .file));
    std.debug.assert(ignored(&set, &cache, &negated, "build", .dir));
    // Every parent in one pass: a file under an ignored directory is ignored.
    var it = set.ancestors(&cache, "build/out/keep.log", .file);
    while (it.next()) |step| {
        if (step.last) |i| if (!negated[i.raw()]) break;
    }
    // --- README:set ---
}

fn walking(gpa: std.mem.Allocator, io: std.Io) !void {
    // --- README:walk ---
    var pattern = try sweep.Pattern.compile(gpa, "src/**/*.zig", .{});
    defer pattern.deinit();
    var walk = try sweep.Walk.open(gpa, io, .cwd(), .{ .pattern = &pattern }, .{
        .hidden = false,
        .files_only = true,
    });
    defer walk.deinit(io);
    while (try walk.next(io)) |entry| {
        // entry.path is borrowed until the next call or deinit.
        std.mem.doNotOptimizeAway(entry.path);
    }
    // --- README:walk ---
}

fn guided(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    // --- README:guide ---
    const Visit = struct {
        failures: usize = 0,

        fn enter(_: *@This(), directory: sweep.Walk.Entry) bool {
            return !std.mem.eql(u8, directory.name(), "node_modules");
        }
        fn failed(v: *@This(), failure: sweep.Walk.Failure) sweep.Walk.OnFailure {
            std.log.warn("{s}: {t}", .{ failure.path, failure.err });
            v.failures += 1;
            return .skip;
        }
    };
    var visit: Visit = .{};
    var walk = try sweep.Walk.open(gpa, io, dir, .everything, .{
        .guide = .of(Visit, &visit, .{ .enter = Visit.enter, .failed = Visit.failed }),
    });
    defer walk.deinit(io);
    // --- README:guide ---
    while (try walk.next(io)) |entry| std.debug.assert(!std.mem.eql(u8, entry.name(), "left"));
    std.debug.assert(visit.failures == 0);
}

fn repository(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, home: ?[]const u8) !void {
    // --- README:repository ---
    var rules = try sweep.ignore.Stack.initRepository(gpa, io, dir, .{ .home = home }, .{});
    defer if (rules) |*stack| stack.deinit();
    var walk = try sweep.Walk.open(gpa, io, dir, .everything, .{
        .ignore = if (rules) |*stack| stack else null,
    });
    defer walk.deinit(io);
    // --- README:repository ---
    _ = try walk.next(io);
}

fn parallel(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    // --- README:parallel ---
    var walk = try sweep.ParallelWalk.open(gpa, io, dir, .everything, .{
        .walk = .{ .files_only = true },
        .tasks = 4,
    });
    defer walk.deinit(io);
    while (try walk.next(io)) |entry| {
        // A directory comes before what is below it; nothing else is ordered.
        std.debug.assert(std.mem.eql(u8, entry.path, "main.zig"));
    }
    // --- README:parallel ---
}
