const std = @import("std");
const expect = @import("shakedown").expect;
const program = @import("program.zig");
const Set = @import("set.zig").Set;
const Options = @import("syntax.zig").Options;
const NoResize = @import("shakedown").alloc.NoResize;

test "W4 conservative construction bounds preserve representable programs" {
    var backing: NoResize = .init(std.testing.allocator);
    const gpa = backing.allocator();
    const pattern = try gpa.alloc(u8, 131_100);
    defer gpa.free(pattern);
    @memset(pattern, '{');
    const options: Options = .{ .syntax = .editorconfig };
    const bounds = try program.Bounds.of(pattern, options);
    try expect.equal(std.math.Order.gt, bounds.nodes.compare(.fromRaw(program.Node.max_arg)));
    var builder: Set.Builder = .init(gpa);
    defer builder.deinit();
    try expect.failure(error.InvalidPattern, builder.add("{", .{ .options = .{ .syntax = .glob } }));
    try expect.equal(@as(u32, 0), (try builder.add("ok", .{})).raw());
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
