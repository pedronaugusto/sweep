//! Deterministic guards for the strategies behind the measured workloads.
const std = @import("std");
const expect = @import("shakedown").expect;
const sweep = @import("../glob.zig");
const pattern_mod = @import("../pattern.zig");
const set_mod = @import("../set.zig");
const tables = @import("../tables.zig");
const builtin = @import("builtin");
const repeat = @import("shakedown").corpus.repeat;

test "compiled plain patterns do not determinize during compile" {
    for ([_][]const u8{ "*.[ch]", "**/README*", "src/**/test_*.zig" }) |text| {
        var p: sweep.Pattern = try .compile(std.testing.allocator, text, .{ .anywhere = true });
        defer p.deinit();
        try std.testing.expect(p.eager == null);
        for ([_][]const u8{ "src/a/test_b.zig", "main.c", "x.h", "a/README.md", "src/lib/a.rs", "" }) |subject| {
            try expect.equal(pattern_mod.matchesBy(&p, subject, .nfa), p.matches(subject));
        }
    }
}

test "9000-unit literal prefix set queries build no DFA states" {
    const text = repeat("ab", 4500) ++ "*";
    const subject = repeat("ab", 4500) ++ "c";
    var b: sweep.Set.Builder = .init(std.testing.allocator);
    defer b.deinit();
    _ = try b.add(text, .{});
    var set = try b.build();
    defer set.deinit();
    var cache: sweep.Set.Cache = try .init(std.testing.allocator, &set, .{ .capacity = .fromRaw(0) });
    defer cache.deinit();
    try std.testing.expect(set.any(&cache, subject, .file));
    try std.testing.expect(!set.any(&cache, subject ++ "/x", .file));
    try expect.equal(@as(u64, 0), cache.stats().states);
}

test "9000-unit repeated ab-star Set queries build no DFA states" {
    var b: sweep.Set.Builder = .init(std.testing.allocator);
    defer b.deinit();
    _ = try b.add(repeat("ab*", 3000), .{});
    var set = try b.build();
    defer set.deinit();
    var cache: sweep.Set.Cache = try .init(std.testing.allocator, &set, .{ .capacity = .fromRaw(0) });
    defer cache.deinit();
    try std.testing.expect(set.any(&cache, repeat("ab", 3000), .file));
    try std.testing.expect(!set.any(&cache, repeat("ab", 2999), .file));
    try expect.equal(@as(u64, 0), cache.stats().states);
}

/// The bytes a set of `lines` rolls into its hashes over `subject`, asked
/// about it whole and then prefix by prefix.
fn expectRolls(lines: []const []const u8, subject: []const u8, whole: u64, prefixes: u64) !void {
    var b: sweep.Set.Builder = .init(std.testing.allocator);
    defer b.deinit();
    for (lines) |text| _ = try b.add(text, .{ .options = .{ .syntax = .glob, .anywhere = true } });
    var set = try b.build();
    defer set.deinit();
    const part = &set.parts[0];
    var acc: set_mod.Accumulator = .{ .set = &set, .kind = .file, .mode = .any };
    var probe: tables.Probe = .{};
    probe.feed(&part.strategies, subject, subject.len, part.reading, &acc, &acc);
    try expect.equal(whole, probe.rolls);
    var cache: sweep.Set.Cache = try .init(std.testing.allocator, &set, .{});
    defer cache.deinit();
    var it = set.ancestors(&cache, subject, .file);
    while (it.next()) |_| {}
    try expect.equal(prefixes, cache.parts[0].probe.rolls);
}

test "a set hashes only the bytes its tables are looked up by" {
    // The count is kept in safe builds.
    if (!builtin.optimize.runtimeSafety()) return error.SkipZigTest;
    const subject = "a/b/c/main.c";
    // No table: the automaton alone reads the subject.
    try expectRolls(&.{"*.{c,h}"}, subject, 0, 0);
    // Extensions: the last component of what is asked, for its two hashes.
    var names: [40][8]u8 = undefined;
    var lines: [names.len][]const u8 = undefined;
    for (&names, &lines, 0..) |*name, *text, i| text.* = try std.mem.print(name, "*.e{d}", .{i});
    try expectRolls(&lines, subject, 2 * "main.c".len, 2 * "abcmain.c".len);
    // Whole paths: every byte once.
    try expectRolls(&.{"a/b/c/main.h"}, subject, subject.len, subject.len);
    // Both.
    try expectRolls(&.{ "a/b/c/main.h", "*.c" }, subject, subject.len + 2 * "main.c".len, subject.len + 2 * "abcmain.c".len);
}
