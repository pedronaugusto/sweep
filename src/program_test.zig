const std = @import("std");
const expect = @import("shakedown").expect;
const program = @import("program.zig");
const parse = @import("parse.zig");
const Set = @import("set.zig").Set;
const Options = @import("syntax.zig").Options;
const NoResize = @import("shakedown").alloc.NoResize;
const Counting = @import("shakedown").alloc.Counting;

test "W4 conservative construction bounds preserve representable programs" {
    // More nodes than an operand names, before anything is known of the program.
    var total: program.Bounds = .{ .nodes = .fromRaw(program.Node.max_arg) };
    try total.append(try parse.bounds("ok", .{}));
    try expect.equal(std.math.Order.gt, total.nodes.compare(.fromRaw(program.Node.max_arg)));
    var backing: NoResize = .init(std.testing.allocator);
    var builder: Set.Builder = .init(backing.allocator());
    defer builder.deinit();
    try expect.failure(error.InvalidPattern, builder.add("{", .{ .options = .{ .syntax = .glob } }));
    try expect.equal(@as(u32, 0), (try builder.add("ok", .{})).raw());
}

test "a pattern is built in room for what it opens, not for each byte that could open something" {
    const gpa = std.testing.allocator;
    const folding: Options = .{ .syntax = .glob, .case = .unicode };
    for ([_]struct { pattern: []const u8, options: Options, classes: usize }{
        .{ .pattern = "*.[ch]", .options = folding, .classes = 1 },
        .{ .pattern = "\\[a\\]", .options = folding, .classes = 0 },
        .{ .pattern = "[[[\\][]x[!]]", .options = folding, .classes = 2 },
        .{ .pattern = "[][[", .options = folding, .classes = 0 },
        .{ .pattern = "[a]", .options = .{ .syntax = .{ .brackets = .none } }, .classes = 0 },
        .{ .pattern = "\\{1..9}{a,b}", .options = .{ .syntax = .editorconfig }, .classes = 0 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.pattern});
        const room = try parse.bounds(case.pattern, case.options);
        try expect.equal(case.classes, room.classes.raw());
        try expect.equal(case.pattern.len + 2 * case.classes, room.ranges.raw());
        try expect.equal(2 * case.pattern.len + 4, room.nodes.raw());
    }
    const repeat = @import("shakedown").corpus.repeat;
    const long = 1 << 16;
    for ([_]struct { []const u8, Options }{
        .{ repeat("\\[", long / 2), folding },
        .{ repeat("[", long - 1) ++ "]", folding },
        .{ repeat("{", long), .{ .syntax = .editorconfig } },
        .{ repeat("(", long), .{ .syntax = .editorconfig } },
    }) |case| {
        var counting: Counting = .init(gpa);
        var builder: Set.Builder = .init(counting.allocator());
        defer builder.deinit();
        _ = try builder.add(case[0], .{ .options = case[1] });
        errdefer std.debug.print("{s}: {d} bytes\n", .{ case[0][0..2], counting.peak_bytes });
        try std.testing.expect(counting.peak_bytes <= 128 * long);
    }
}

test "every interval compiles in the room its width asks for" {
    const gpa = std.testing.allocator;
    const least = std.math.minInt(i64);
    const most = std.math.maxInt(i64);
    const ends = [_]i64{ least, least + 1, -1_000_000_000_000_000_001, -98_765, -101, -10, -9, -1, 0, 1, 9, 10, 99, 101, 12_345, 1_000_000_000_000_000_001, most - 1, most };
    const options: Options = .{ .syntax = .{ .numeric_ranges = true } };
    for (ends, 0..) |lo, i| for (ends[i..]) |hi| {
        var text: [64]u8 = undefined;
        const pattern = try std.mem.print(&text, "{{{d}..{d}}}", .{ lo, hi });
        errdefer std.debug.print("{s}\n", .{pattern});
        const room = try parse.bounds(pattern, options);
        const nodes = try gpa.alloc(program.Node, room.nodes.raw());
        defer gpa.free(nodes);
        const classes = try gpa.alloc(program.Class, room.classes.raw());
        defer gpa.free(classes);
        var b: program.Builder = .{ .nodes = nodes, .classes = classes, .ranges = &.{}, .frames = &.{} };
        try parse.parse(&b, pattern, options, .{});
    };
}

test "W4 combined bounds preserve their owner on arithmetic failure" {
    var arithmetic: program.Bounds = .{ .ranges = .fromRaw(std.math.maxInt(usize)) };
    try expect.failure(error.PatternTooLong, arithmetic.append(.{ .ranges = .fromRaw(1) }));
    try expect.equal(std.math.maxInt(usize), arithmetic.ranges.raw());
    try expect.equal(@as(usize, 0), arithmetic.nodes.raw());
}

test "W4 semantic domains retain scalar and packed instruction layouts" {
    try expect.equal(@sizeOf(u32), @sizeOf(Set.Index));
    try expect.equal(@sizeOf(u32), @sizeOf(Set.Count));
    try expect.equal(@sizeOf(usize), @sizeOf(Set.Bytes));
    try expect.equal(@sizeOf(u32), @sizeOf(program.Node));
    try expect.equal(@as(usize, 4 * @sizeOf(usize)), @sizeOf(program.Bounds));
}
