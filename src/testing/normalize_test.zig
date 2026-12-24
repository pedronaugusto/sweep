const std = @import("std");
const shakedown = @import("shakedown");
const testdata = @import("testdata");
const sweep = @import("../glob.zig");
const normal = @import("../normal.zig");
const t = std.testing;
const expect = @import("shakedown").expect;
const options: sweep.Options = .{ .syntax = .glob, .normalization = .nfc };

test "NFC parsed syntax and composed wildcard boundaries" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "[é]", "e\u{301}", true },
        .{ "[e\u{301}]", "é", true },
        .{ "[é]", "e", false },
        .{ "?", "e\u{301}", true },
        .{ "??", "e\u{301}", false },
        .{ "[!é]", "e\u{301}", false },
        .{ "[è-ê]", "e\u{301}", true },
        .{ "\\e\u{301}", "é", true },
        .{ "é*", "e\u{301}abc", true },
        .{ "e?", "é", false },
        .{ "?\u{301}", "é", false },
        .{ "[\\e\u{301}]", "é", true },
        .{ "각", "\u{1100}\u{1161}\u{11a8}", true },
        .{ "\u{212b}", "A\u{30a}", true },
        .{ "?", "\u{344}", false },
        .{ "??", "\u{344}", true },
        .{ "q\u{323}\u{307}", "q\u{307}\u{323}", true },
        .{ "\xff?", "\xffe\u{301}", true },
        .{ "\xff", "\xfe", false },
    };
    for (cases) |c| {
        try expect.equal(c[2], try sweep.match(c[0], c[1], options));
        var p = try sweep.Pattern.compile(t.allocator, c[0], options);
        defer p.deinit();
        try expect.equal(c[2], p.matches(c[1]));
        var b: sweep.Set.Builder = .init(t.allocator);
        defer b.deinit();
        _ = try b.add(c[0], .{ .options = options });
        var s = try b.build();
        defer s.deinit();
        var cache: sweep.Set.Cache = try .init(t.allocator, &s, .{});
        defer cache.deinit();
        try expect.equal(c[2], s.any(&cache, c[1], .file));
    }
    for ([_][]const u8{ "[\u{344}]", "[q\u{301}]", "[\u{958}]", "[a-\u{344}]" }) |p| {
        try expect.failure(error.InvalidPattern, sweep.Pattern.compile(t.allocator, p, options));
    }
    try t.expect(!try sweep.match("é", "e\u{301}", .{}));
    try t.expect(!try sweep.match("[é]", "e\u{301}", .{}));
}

test "a bracket that never closes is literal, whatever its text composes to" {
    const lenient: sweep.Options = .{ .syntax = .posix, .normalization = .nfc };
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "[q\u{303}.txt", "[q\u{303}.txt", true },
        .{ "[a-q\u{303}", "[a-q\u{303}", true },
        .{ "[[q\u{303}*", "[[q\u{303}x", true },
        .{ "[q\u{303}", "q", false },
        .{ "[q\u{303}", "[q", false },
    }) |row| {
        errdefer std.debug.print("{s}\n", .{row[0]});
        try expect.equal(row[2], try sweep.match(row[0], row[1], lenient));
        var p = try sweep.Pattern.compile(t.allocator, row[0], lenient);
        defer p.deinit();
        try expect.equal(row[2], p.matches(row[1]));
    }
    // One that closes is refused where the member stands, and an unclosed
    // one under strict brackets for being unclosed.
    var diagnostics: sweep.Diagnostics = .{};
    var given = lenient;
    given.diagnostics = &diagnostics;
    try expect.failure(error.InvalidPattern, sweep.match("x[a-q\u{303}q\u{301}]", "a", given));
    try expect.equal(sweep.Diagnostics.Reason.multi_scalar_member, diagnostics.reason);
    try expect.equal(@as(usize, 4), diagnostics.offset);
    given.syntax.brackets = .strict;
    try expect.failure(error.InvalidPattern, sweep.match("[q\u{303}", "a", given));
    try expect.equal(sweep.Diagnostics.Reason.unclosed_bracket, diagnostics.reason);
}

test "an escaped backslash in a bracket is a member, composed or not" {
    const rows = [_]struct { []const u8, []const u8, bool }{
        .{ "[\\\\]", "\\", true },
        .{ "[\\\\]", "]", false },
        .{ "[\\\\a]", "\\", true },
        .{ "[\\\\a]", "a", true },
        .{ "[\\\\\\]]", "]", true },
        .{ "[+-\\\\]", "A", true },
        .{ "[+-\\\\]", "\\", true },
        .{ "[+-\\\\]", "]", false },
        .{ "[!\\\\]", "\\", false },
    };
    for (rows) |r| for ([_]@TypeOf(options.normalization){ .exact, .nfc }) |mode| {
        const opts: sweep.Options = .{ .syntax = .glob, .normalization = mode };
        errdefer std.debug.print("{s} against {s}, {t}\n", .{ r[0], r[1], mode });
        try expect.equal(r[2], try sweep.match(r[0], r[1], opts));
        var p = try sweep.Pattern.compile(t.allocator, r[0], opts);
        defer p.deinit();
        try expect.equal(r[2], p.matches(r[1]));
    };
}

test "under git's folding an escape keeps its own letter's case, composed or not" {
    const rows = [_]struct { []const u8, []const u8, bool }{
        .{ "\\#README", "#README", true },
        .{ "\\#README", "#readme", true },
        .{ "\\README", "README", false },
        .{ "a\\B", "ab", false },
        .{ "a\\B", "aB", false },
        .{ "\\aB", "AB", true },
        .{ "A\\bC", "abc", true },
    };
    for (rows) |r| for ([_]@TypeOf(options.normalization){ .exact, .nfc }) |mode| {
        const opts: sweep.Options = .{ .case = .ascii_git, .normalization = mode };
        errdefer std.debug.print("{s} against {s}, {t}\n", .{ r[0], r[1], mode });
        try expect.equal(r[2], try sweep.match(r[0], r[1], opts));
        var p = try sweep.Pattern.compile(t.allocator, r[0], opts);
        defer p.deinit();
        try expect.equal(r[2], p.matches(r[1]));
    };
}

test "a bracket taken literally for its separator composes as the text around it" {
    const composed = [_]struct { []const u8, []const u8, bool }{
        .{ "[e\u{301}/x]", "[\u{e9}/x]", true },
        .{ "[e\u{301}/x]", "[e\u{301}/x]", true },
        .{ "[\u{e9}/x]", "[e\u{301}/x]", true },
        .{ "[x/\\e\u{301}]", "[x/\u{e9}]", true },
        .{ "[x/q\u{307}\u{323}]", "[x/q\u{323}\u{307}]", true },
        .{ "[x/y]\u{307}\u{323}", "[x/y]\u{323}\u{307}", true },
        .{ "e\u{301}[e\u{301}/", "\u{e9}[\u{e9}/", true },
        .{ "[e\u{301}/x]", "[e/x]", false },
    };
    // What needs no composing reads alike without it.
    const plain = [_]struct { []const u8, []const u8, bool }{
        .{ "[*/?]", "[*/?]", true },
        .{ "[*/?]", "[a/b]", false },
        .{ "[a/\\]b]c", "[a/]b]c", true },
        .{ "[a\\/b/c]", "[a/b/c]", true },
        .{ "[a/\\", "[a/\\", true },
        .{ "[[a/b]", "[[a/b]", true },
        .{ "{[a/b,c],d}", "[a/b,c]", true },
        .{ "{[a/b,c],d}", "d", true },
        .{ "[a/b]*", "[a/b]cd", true },
        .{ "[a/b][cd]", "[a/b]c", true },
    };
    for (composed) |r| try literalBracket(r[0], r[1], r[2], .nfc);
    for (plain) |r| for ([_]@TypeOf(options.normalization){ .exact, .nfc }) |mode| try literalBracket(r[0], r[1], r[2], mode);
}

fn literalBracket(pattern: []const u8, subject: []const u8, want: bool, mode: @TypeOf(options.normalization)) !void {
    const opts: sweep.Options = .{ .syntax = .{ .braces = true, .unit = .utf8, .bracket_separator_literal = true }, .normalization = mode };
    errdefer std.debug.print("{s} against {s}, {t}\n", .{ pattern, subject, mode });
    try expect.equal(want, try sweep.match(pattern, subject, opts));
    var p = try sweep.Pattern.compile(t.allocator, pattern, opts);
    defer p.deinit();
    try expect.equal(want, p.matches(subject));
}

test "Composed reads a text's backslash as a scalar like any other, at its offsets" {
    // decomposed é composes; each backslash is the text's own, never an escape.
    var it: sweep.Composed = .init("a\\e\u{301}\\\\");
    const want = [_]struct { u21, usize }{ .{ 'a', 1 }, .{ '\\', 2 }, .{ 0xe9, 5 }, .{ '\\', 6 }, .{ '\\', 7 } };
    for (want) |w| {
        try expect.equal(@as(?u21, w[0]), it.next());
        try expect.equal(w[1], it.at);
    }
    try expect.equal(@as(?u21, null), it.next());
}

fn codes(bytes: []const u8, out: []u21) []u21 {
    var it: sweep.Composed = .init(bytes);
    var n: usize = 0;
    while (it.next()) |cp| {
        out[n] = cp;
        n += 1;
    }
    return out[0..n];
}
fn encode(text: []const u8, out: []u8) ![]u8 {
    var parts = std.mem.tokenizeScalar(u8, text, ' ');
    var n: usize = 0;
    while (parts.next()) |part| {
        const cp = try std.fmt.parseInt(u21, part, 16);
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &buf);
        @memcpy(out[n..][0..len], buf[0..len]);
        n += len;
    }
    return out[0..n];
}
test "NFC Unicode 18 complete normalization conformance corpus" {
    var lines = std.mem.splitScalar(u8, testdata.file("NormalizationTest.txt"), '\n');
    var rows: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' or line[0] == '@') continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        var bytes: [5][256]u8 = undefined;
        var values: [5][]u8 = undefined;
        for (&values, &bytes) |*v, *buf| v.* = try encode(fields.next().?, buf);
        var expected: [128]u21 = undefined;
        const want = codes(values[1], &expected);
        for (values[0..3]) |v| {
            var actual: [128]u21 = undefined;
            try expect.equalSlices(u21, want, codes(v, &actual));
        }
        const kwant = codes(values[3], &expected);
        for (values[3..5]) |v| {
            var actual: [128]u21 = undefined;
            try expect.equalSlices(u21, kwant, codes(v, &actual));
        }
        rows += 1;
    }
    try t.expect(rows > 19000);
}

test "NFC ancestor captures folding and mixed set policies" {
    var p = try sweep.Pattern.compile(t.allocator, "café/?", options);
    defer p.deinit();
    const subject = "cafe\u{301}/e\u{301}/child";
    try expect.equal(@as(?usize, "cafe\u{301}/e\u{301}".len), p.ancestor(subject));
    try t.expect(p.leadsTo("cafe\u{301}"));
    var cache = try p.captureCache(t.allocator);
    defer cache.deinit();
    var out: [1]?sweep.Pattern.Capture = undefined;
    try t.expect(try p.captures(&cache, "cafe\u{301}/e\u{301}", &out));
    try t.expectEqualStrings("e\u{301}", "cafe\u{301}/e\u{301}"[out[0].?.start..out[0].?.end]);
    var folded = options;
    folded.case = .unicode;
    try t.expect(try sweep.match("[É]", "e\u{301}", folded));
    var b: sweep.Set.Builder = .init(t.allocator);
    defer b.deinit();
    _ = try b.add("é", .{ .options = .{ .syntax = .glob } });
    _ = try b.add("é", .{ .options = options });
    var s = try b.build();
    defer s.deinit();
    var c: sweep.Set.Cache = try .init(t.allocator, &s, .{ .capacity = .fromRaw(256) });
    defer c.deinit();
    try expect.equal(@as(?sweep.Set.Index, .fromRaw(1)), s.first(&c, "e\u{301}", .file));
    var ancestors = s.ancestors(&c, "e\u{301}/x", .file);
    try expect.equal(@as(?sweep.Set.Index, .fromRaw(1)), ancestors.next().?.last);
}
test "NFC unbounded combining runs remain canonically ordered" {
    const long = shakedown.corpus.repeat("\u{315}\u{300}", 2048);
    var it: normal.Iterator = .init(long, false);
    for (0..2048) |_| try expect.equal(@as(?u21, 0x300), it.next());
    for (0..2048) |_| try expect.equal(@as(?u21, 0x315), it.next());
    try expect.equal(@as(?u21, null), it.next());
}

test "NFC alternate separators stay parsed syntax and original offsets" {
    const opts: sweep.Options = .{ .syntax = .{ .unit = .utf8, .escape = false, .alternate_separator = '\\' }, .normalization = .nfc, .anywhere = true };
    const rows = [_]struct { []const u8, []const u8, bool }{
        .{ "dir\\[é]", "dir/e\u{301}", true },
        .{ "dir/[é]", "dir\\e\u{301}", true },
        .{ "dir\\?", "other/dir/e\u{301}", false },
        .{ "[é]", "dir\\e\u{301}", true },
    };
    for (rows) |r| {
        try expect.equal(r[2], try sweep.match(r[0], r[1], opts));
        var p = try sweep.Pattern.compile(t.allocator, r[0], opts);
        defer p.deinit();
        try expect.equal(r[2], p.matches(r[1]));
    }
}

fn allocationCase(gpa: std.mem.Allocator) !void {
    var p = try sweep.Pattern.compile(gpa, "café/[é]", options);
    defer p.deinit();
    try t.expect(p.matches("cafe\u{301}/e\u{301}"));
    var b: sweep.Set.Builder = .init(gpa);
    defer b.deinit();
    _ = try b.add("café/[é]", .{ .options = options });
    var s = try b.build();
    defer s.deinit();
    var c: sweep.Set.Cache = try .init(gpa, &s, .{ .capacity = .fromRaw(256) });
    defer c.deinit();
    try t.expect(s.any(&c, "cafe\u{301}/e\u{301}", .file));
}
test "NFC allocation failures leave no partial owner" {
    var no_resize: shakedown.alloc.NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(no_resize.allocator(), allocationCase, .{});
}

test "alternate separators stop ancestor prefixes at original byte offsets" {
    for ([_]@TypeOf(options.normalization){ .exact, .nfc }) |mode| {
        const opts: sweep.Options = .{ .syntax = .{ .unit = .utf8, .escape = false, .alternate_separator = '\\' }, .normalization = mode, .anywhere = true };
        for ([_][]const u8{ "cache\\one\\two", "cache/one\\two", "cache\\one/two" }) |subject| {
            var b: sweep.Set.Builder = .init(t.allocator);
            defer b.deinit();
            _ = try b.add("cache/*", .{ .options = opts });
            var set = try b.build();
            defer set.deinit();
            var c: sweep.Set.Cache = try .init(t.allocator, &set, .{ .capacity = .fromRaw(1) });
            defer c.deinit();
            var prefixes = set.ancestors(&c, subject, .file);
            const dir = prefixes.next().?;
            try expect.equal(@as(usize, 5), dir.end);
            try expect.equal(@as(?sweep.Set.Index, null), dir.last);
            const entry = prefixes.next().?;
            try expect.equal(@as(usize, 9), entry.end);
            try expect.equal(@as(?sweep.Set.Index, .fromRaw(0)), entry.last);
            const tail = prefixes.next().?;
            try expect.equal(subject.len, tail.end);
            try expect.equal(@as(?sweep.Set.Index, null), tail.last);
            try t.expect(prefixes.next() == null);
        }
    }
}

test "alternate ancestor separators preserve composed offsets and set grammar" {
    for ([_]usize{ 1, 4096 }) |capacity| {
        const opts: sweep.Options = .{ .syntax = .{ .unit = .utf8, .escape = false, .alternate_separator = '\\' }, .normalization = .nfc, .anywhere = true };
        var b: sweep.Set.Builder = .init(t.allocator);
        defer b.deinit();
        _ = try b.add("[é]", .{ .options = opts });
        var incompatible = opts;
        incompatible.syntax.alternate_separator = null;
        try expect.failure(error.SeparatorMismatch, b.add("x", .{ .options = incompatible }));
        var set = try b.build();
        defer set.deinit();
        var cache: sweep.Set.Cache = try .init(t.allocator, &set, .{ .capacity = .fromRaw(capacity) });
        defer cache.deinit();
        var direct: sweep.Set.Cache = try .init(t.allocator, &set, .{ .capacity = .fromRaw(capacity) });
        defer direct.deinit();
        const subject = "\\w\\e\u{301}\\child";
        var it = set.ancestors(&cache, subject, .file);
        for ([_]usize{ 0, 2, 6, subject.len }) |end| {
            const step = it.next().?;
            try expect.equal(end, step.end);
            const kind: sweep.Set.Kind = if (end == subject.len) .file else .dir;
            try expect.equal(set.last(&direct, subject[0..end], kind), step.last);
            try expect.equal(@as(?sweep.Set.Index, if (end == 6) .fromRaw(0) else null), step.last);
        }
        try t.expect(it.next() == null);
    }
}
