//! `escape` against the matcher: an escaped literal matches itself.
const std = @import("std");
const expect = @import("shakedown").expect;
const sweep = @import("../glob.zig");
const gen = @import("gen.zig");
const shake = @import("shakedown");

fn escapeOne(_: void, c: *shake.Case) anyerror!void {
    const s = c.source;
    var text_buf: [24]u8 = undefined;
    const options = gen.options(s);
    const text = gen.string(s, &text_buf, &gen.any_text);
    var out: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    sweep.escape(&w, text, options.syntax) catch |err| switch (err) {
        error.Unrepresentable => {
            const quotable = options.syntax.escape or options.syntax.brackets != .none;
            try std.testing.expect(!quotable);
            return;
        },
        error.WriteFailed => unreachable,
    };
    const pattern = w.buffered();
    const matched = try sweep.match(pattern, text, options);
    if (!matched) {
        std.debug.print("escape: \"{f}\" -> \"{f}\" ({any})\n", .{ std.zig.fmtString(text), std.zig.fmtString(pattern), options });
        return error.TestUnexpectedResult;
    }
    try expect.equal(sweep.literalPrefix(pattern, options.syntax) == pattern.len, std.mem.eql(u8, pattern, text));
}

test "an escaped literal matches itself" {
    try shake.check(std.testing.allocator, {}, escapeOne, .{ .cases = 4000 });
}

test "escape quotes with brackets when escapes are off" {
    var out: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try sweep.escape(&w, "a*b[c", .{ .escape = false });
    try std.testing.expectEqualStrings("a[*]b[[]c", w.buffered());
    try std.testing.expect(try sweep.match(w.buffered(), "a*b[c", .{ .syntax = .{ .escape = false } }));
    // `[!` negates, so a `!` is written bare and the `(` after it quoted.
    const extglob: sweep.Syntax = .{ .extglob = true, .escape = false };
    for ([_][]const u8{ "a!b", "a!b*", "!", "!(a)", "!!(a|b)", "@(a)!" }) |text| {
        w = .fixed(&out);
        try sweep.escape(&w, text, extglob);
        try std.testing.expect(try sweep.match(w.buffered(), text, .{ .syntax = extglob }));
        try std.testing.expect(!try sweep.match(w.buffered(), "ax", .{ .syntax = extglob }));
    }
    w = .fixed(&out);
    try expect.failure(error.Unrepresentable, sweep.escape(&w, "a*", .{ .escape = false, .brackets = .none }));
}

/// Holds an escaped `text` to itself and to nothing a directory further down.
fn escapeAnchored(text: []const u8, options: sweep.Options) !void {
    errdefer std.debug.print("escape: \"{f}\" ({any})\n", .{ std.zig.fmtString(text), options });
    var out: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try sweep.escape(&w, text, options.syntax);
    try std.testing.expect(try sweep.match(w.buffered(), text, options));
    var below: [32]u8 = undefined;
    try std.testing.expect(!try sweep.match(w.buffered(), try std.mem.print(&below, "x/{s}", .{text}), options));
    if (std.mem.startsWith(u8, text, "/")) try std.testing.expect(!try sweep.match(w.buffered(), text[1..], options));
}

fn escapeAnchoredOne(_: void, c: *shake.Case) anyerror!void {
    var text_buf: [24]u8 = undefined;
    try escapeAnchored(gen.string(c.source, &text_buf, &gen.any_text), .{ .syntax = .editorconfig });
}

test "an escaped literal is anchored where a leading separator anchors" {
    for ([_][]const u8{ "", "/", "/a.c", "//a", "a.c", "a/b.c", "[a", "[a/b]", "{1..3}" }) |text| {
        try escapeAnchored(text, .{ .syntax = .editorconfig });
        try escapeAnchored(text, .{ .syntax = .{ .root_slash = true } });
        try escapeAnchored(text, .{ .syntax = .{ .root_slash = true, .basename = true, .escape = false } });
    }
    const windows: sweep.Options = .{ .syntax = .{ .root_slash = true, .basename = true, .escape = false, .alternate_separator = '\\' } };
    for ([_][]const u8{ "\\a.c", "a\\b.c", "a.c" }) |text| try escapeAnchored(text, windows);
    const plain: sweep.Options = .{ .syntax = .{ .root_slash = true, .basename = true, .escape = false, .brackets = .none } };
    for ([_][]const u8{ "/a.c", "a.c" }) |text| try escapeAnchored(text, plain);
    try shake.check(std.testing.allocator, {}, escapeAnchoredOne, .{ .cases = 2000 });
}
