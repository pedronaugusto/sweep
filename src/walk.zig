//! Optional filesystem expansion. The matcher stays pure; the walk owns
//! directory handles and path buffers and takes Io on every blocking call.
const std = @import("std");
const options_mod = @import("walk/options.zig");
const Collected = @import("walk/Collected.zig");
const Descent = @import("walk/Descent.zig");
const Judge = @import("walk/Judge.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Matcher = options_mod.Matcher;
/// Owned expansion results. Paths stay valid until deinit.
pub const Paths = @import("walk/Paths.zig");

/// A walk whose directories are read by several tasks of the caller's `std.Io`.
pub const Parallel = @import("walk/Parallel.zig");

/// A filesystem glob expansion, depth first. `dir`, the matcher and its set
/// cache are borrowed and must outlive the walk. Paths use `/` on every
/// platform.
pub const Walk = struct {
    /// Private: decides about each name, and holds the path.
    judge: Judge,
    /// Private: the directories open.
    descent: Descent = .{},
    /// Private: every match, in lexical order.
    collected: ?Collected = null,

    pub const Options = options_mod.Options;
    pub const Depth = options_mod.Depth;
    pub const Order = options_mod.Order;
    pub const Sibling = options_mod.Sibling;
    pub const Entry = options_mod.Entry;
    pub const Guide = options_mod.Guide;
    pub const Failure = options_mod.Failure;
    pub const OnFailure = options_mod.OnFailure;
    pub const OpenError = options_mod.OpenError;
    pub const NextError = options_mod.NextError;

    /// Opens a walk, starting at the base of a pattern that matches names
    /// as spelled, at the `.` and `..` that one folding case or composing
    /// starts with, and at `dir` for any other matcher.
    /// Only `/` path separators are valid for filesystem expansion.
    ///
    /// A component a pattern writes `.` or `..` is stepped through wherever
    /// it stands, as a shell's glob does (`src/./*.c`, `*/../lib/*.c`), and
    /// the path returned holds it. Neither is an entry: no wildcard finds
    /// one, `Options.hidden` hides none, and an ignore stack is asked about
    /// the path they lead to.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, matcher: Matcher, options: Options) OpenError!Walk {
        if (Judge.separatorOf(matcher) != '/') return error.InvalidSeparator;
        var walk: Walk = .{ .judge = try .init(gpa, matcher, options) };
        errdefer walk.deinit(io);
        if (options.order == .lexical) walk.collected = .{ .paths = .{ .gpa = gpa } };
        var entered = (try walk.judge.start(io, dir)) orelse return walk;
        try walk.descent.push(io, &walk.judge, &entered);
        return walk;
    }

    /// Releases every owned directory and buffer. The caller's root stays open.
    pub fn deinit(w: *Walk, io: Io) void {
        w.descent.deinit(io, &w.judge);
        if (w.collected) |*all| all.deinit();
        w.judge.deinit();
        w.* = undefined;
    }

    /// Returns the next match, pruning directories that cannot lead to one.
    ///
    /// Without a guide a failure is returned as it happens. Asked again the
    /// walk goes on past it: a directory that could not be opened is still
    /// returned where it matches, and one that could not be listed is left
    /// with what was read of it.
    pub fn next(w: *Walk, io: Io) NextError!?Entry {
        if (w.collected) |*all| return all.next(io, w, w.judge.options.contents_first);
        return w.nextRaw(io);
    }

    /// Private: the next match as the walk goes.
    pub fn nextRaw(w: *Walk, io: Io) NextError!?Entry {
        return w.descent.next(io, &w.judge);
    }
};

/// Expands a Pattern or Set against a directory, with caller-owned results.
/// The first failure ends it, and frees them, unless `Options.guide` passes it over.
pub fn expand(gpa: Allocator, io: Io, dir: Io.Dir, matcher: Matcher, options: Walk.Options) Walk.NextError!Paths {
    var unsorted = options;
    if (options.order == .lexical) unsorted.order = .filesystem;
    var walk = try Walk.open(gpa, io, dir, matcher, unsorted);
    defer walk.deinit(io);
    var paths: Paths = .{ .gpa = gpa };
    errdefer paths.deinit();
    while (try walk.next(io)) |entry| try paths.add(entry);
    if (options.order == .lexical) paths.sort(options.contents_first);
    return paths;
}

test {
    _ = Judge;
    _ = @import("relative.zig");
    _ = @import("testing/walk_test.zig");
    _ = @import("testing/walk_options_test.zig");
    _ = @import("testing/parallel_test.zig");
    _ = @import("testing/contract_test.zig");
}
