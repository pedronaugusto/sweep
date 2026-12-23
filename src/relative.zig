//! Paths that hold `.` or `..`, which a walk makes where a pattern writes
//! such a component. As in a shell's glob only the pattern's own `.` and
//! `..` stand for them, never a wildcard, though to a wildcard matched on
//! its own (`Pattern.matches`) they are names like any other.
const std = @import("std");
const program_mod = @import("program.zig");
const nfa = @import("nfa.zig");
const dfa = @import("dfa.zig");

const Allocator = std.mem.Allocator;
const Program = program_mod.Program;

/// Whether `component` names a directory by where a walk stands, not an
/// entry.
pub fn isRelative(component: []const u8) bool {
    return std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..");
}

/// A program with a component written `.` or `..`, and its live threads.
/// Borrowed from the pattern or the set.
pub const Written = struct { program: Program, live: []const u2 };

/// Whether a component of the pattern is `.` or `..` as written: in some
/// alternative, with no wildcard in it.
pub fn writes(gpa: Allocator, p: Program) Allocator.Error!bool {
    if (!endsInDot(p)) return false;
    const words = try gpa.alloc(u64, room(p));
    defer gpa.free(words);
    var sim: nfa.Sim = .init(p, scratch(words, p));
    sim.begin(.written, .every_component);
    for (0..2) |_| {
        if (!sim.stepTo('.', .written)) return false;
        var it = sim.threads();
        while (it.next()) |k| if (p.nodes[k].op == .sep or p.nodes[k].op == .accept) return true;
    }
    return false;
}

/// Whether what follows some literal `.` can end a component. Turns almost
/// every pattern away before anything is allocated.
fn endsInDot(p: Program) bool {
    for (p.nodes, 0..) |node, k| {
        if (!isDot(node)) continue;
        // A leading dot's second node stands for the same `.`.
        const after = p.nodes[if (node.op == .dot) k + 2 else k + 1];
        switch (after.op) {
            .sep, .accept, .split, .jump, .save => return true,
            else => {},
        }
    }
    return false;
}

fn isDot(node: program_mod.Node) bool {
    return node.op == .dot or (node.op == .lit and node.arg == '.');
}

/// Words of scratch one simulation of `p` takes.
fn room(p: Program) usize {
    return 7 * nfa.words(p.nodes.len);
}

fn scratch(words: []u64, p: Program) nfa.Scratch {
    const n = nfa.words(p.nodes.len);
    return .{
        .reach = .{ words[0..n], words[n .. 2 * n], words[2 * n .. 3 * n] },
        .kernel = words[3 * n .. 4 * n],
        .seen = .{ words[4 * n .. 5 * n], words[5 * n .. 6 * n], words[6 * n .. 7 * n] },
    };
}

/// Answers for paths that hold `.` or `..`, each read by a literal of the
/// pattern alone.
pub const Reader = struct {
    written: std.ArrayList(Written) = .empty,
    words: []u64 = &.{},
    /// The most `.` and `..` a path holds: as many as a pattern writes, so a
    /// repeated group that holds one comes to an end.
    most: usize = 0,

    pub const Answer = struct {
        /// The path matches.
        matches: bool = false,
        /// Something below it could.
        leads: bool = false,
    };

    pub fn deinit(r: *Reader, gpa: Allocator) void {
        r.written.deinit(gpa);
        gpa.free(r.words);
        r.* = undefined;
    }

    /// Adds a program that `writes` a relative component.
    pub fn add(r: *Reader, gpa: Allocator, written: Written) Allocator.Error!void {
        try r.written.ensureUnusedCapacity(gpa, 1);
        if (room(written.program) > r.words.len) {
            const words = try gpa.alloc(u64, room(written.program));
            gpa.free(r.words);
            r.words = words;
        }
        r.written.appendAssumeCapacity(written);
        var dots: usize = 0;
        for (written.program.nodes) |node| dots += @intFromBool(isDot(node));
        r.most = @max(r.most, dots);
    }

    /// Reads `path`, a directory or, unless `directory`, a file.
    pub fn ask(r: *Reader, path: []const u8, directory: bool) Answer {
        var answer: Answer = .{};
        for (r.written.items) |written| {
            const one = read(written, scratch(r.words, written.program), path, directory);
            answer.matches = answer.matches or one.matches;
            answer.leads = answer.leads or one.leads;
            if (answer.matches and answer.leads) break;
        }
        return answer;
    }

    fn read(written: Written, memory: nfa.Scratch, path: []const u8, directory: bool) Answer {
        const p = written.program;
        const separator = p.reading.separator orelse return .{};
        var sim: nfa.Sim = .init(p, memory);
        var components = std.mem.splitScalar(u8, path, '/');
        var component = components.first();
        var how = reading(component);
        sim.begin(how, .start);
        while (true) {
            var units = p.reading.iterator(component);
            while (units.next()) |code| if (!sim.stepTo(code, how)) return .{};
            component = components.next() orelse break;
            how = reading(component);
            if (!sim.stepTo(separator, how)) return .{};
        }
        var answer: Answer = .{};
        var ends = sim.threads();
        while (ends.next()) |k| {
            const node = p.nodes[k];
            // The low bit is `dir_only`.
            if (node.op == .accept and (directory or node.arg & 1 == 0)) answer.matches = true;
        }
        if (!directory or !sim.step(separator)) return answer;
        var below = sim.threads();
        while (below.next()) |k| if (dfa.alive(written.live, k, sim.start)) {
            answer.leads = true;
            break;
        };
        return answer;
    }

    fn reading(component: []const u8) nfa.Sim.Reading {
        return if (isRelative(component)) .written else .any;
    }
};

test writes {
    const parse = @import("parse.zig");
    const syntax = @import("syntax.zig");
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "..", true },
        .{ "src/./*.c", true },
        .{ "\\../x", true },
        .{ "**/..", true },
        .{ "{*.,..}/x", true },
        .{ "{a/,b}./x", true },
        .{ "src/*.{c,h}", false },
        .{ "src/.*", false },
        .{ "*./x", false },
        .{ "**../x", false },
        .{ "[.]/x", false },
        .{ "?./x", false },
        .{ "...", false },
        .{ "a./b", false },
        .{ "", false },
    }) |case| for ([_]syntax.Syntax.LeadingDot{ .ordinary, .explicit }) |leading| {
        const options: syntax.Options = .{ .syntax = .{ .braces = true, .leading_dot = leading } };
        var nodes: [64]program_mod.Node = undefined;
        var classes: [4]program_mod.Class = undefined;
        var ranges: [8]program_mod.Range = undefined;
        var frames: [4]program_mod.Frame = undefined;
        var b: program_mod.Builder = .{ .nodes = &nodes, .classes = &classes, .ranges = &ranges, .frames = &frames };
        try parse.parse(&b, case[0], options, .{});
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expect(try writes(std.testing.allocator, b.program(.of(options))) == case[1]);
    };
}
