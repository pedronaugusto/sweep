//! Optional filesystem expansion. The matcher stays pure; the walk owns
//! directory handles and path buffers and takes Io on every blocking call.
const std = @import("std");
const aegis = @import("aegis");
const ignore = @import("ignore.zig");
const options_mod = @import("walk/options.zig");
const Judge = @import("walk/Judge.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Matcher = options_mod.Matcher;
/// Owned expansion results. Paths stay valid until deinit.
pub const Paths = @import("walk/Paths.zig");

/// A filesystem glob expansion, depth first. `dir`, the matcher and its set cache are
/// borrowed and must outlive the walk. Paths use `/` on every platform.
pub const Walk = struct {
    /// Private: decides about each name, and holds the path.
    judge: Judge,
    /// Private: the directories open, outermost first. Each lives in `pool`, so it
    /// stays where it is while the stack grows: its handle has one owner,
    /// at one address.
    frames: std.ArrayList(*Frame) = .empty,
    /// Private: where the frames live.
    pool: std.heap.MemoryPool(Frame) = .empty,
    /// Private: a match whose directory failed, returned by the call after the failure's.
    owed: ?Entry = null,
    /// Private: in lexical order the matches read so far, sorted once `complete`.
    collected: ?Paths = null,
    /// Private: whether every match is in `collected`.
    complete: bool = false,
    /// Private: the next of `collected`.
    index: usize = 0,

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

    const Frame = struct {
        dir: aegis.own.Dir,
        place: Judge.Place,
        reading: Judge.Reading,
        /// Where the ignore stack stood below this directory's files, where
        /// one is asked.
        mark: ?ignore.Mark,
        /// The directory itself, returned once what is below it was.
        after: ?Entry = null,
    };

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
        if (try walk.judge.start(io, dir)) |entered| try walk.push(io, entered);
        return walk;
    }

    /// Releases every owned directory and buffer. The caller's root stays open.
    pub fn deinit(w: *Walk, io: Io) void {
        while (w.frames.items.len > 0) _ = w.pop(io); // each frame's own entry is not returned any more
        w.frames.deinit(w.judge.gpa);
        w.pool.deinit(w.judge.gpa);
        if (w.collected) |*paths| paths.deinit();
        w.judge.deinit();
        w.* = undefined;
    }

    /// Returns the next match, pruning directories that cannot lead to one.
    ///
    /// Without a guide a failure is returned as it happens. Asked again the walk
    /// goes on past it: a directory that could not be opened is still returned where
    /// it matches, and one that could not be listed is left with what was read of it.
    pub fn next(w: *Walk, io: Io) NextError!?Entry {
        if (w.judge.options.order != .lexical) return w.nextRaw(io);
        if (w.collected == null) w.collected = .{ .gpa = w.judge.gpa };
        const paths = &w.collected.?;
        if (!w.complete) {
            while (try w.nextRaw(io)) |entry| try paths.add(entry);
            paths.sort(w.judge.options.contents_first);
            w.complete = true;
        }
        const entries = paths.items();
        if (w.index == entries.len) return null;
        const entry = entries[w.index];
        w.index += 1;
        return entry;
    }

    fn nextRaw(w: *Walk, io: Io) NextError!?Entry {
        if (w.owed) |entry| {
            w.owed = null;
            return entry;
        }
        while (w.frames.items.len > 0) {
            const frame = w.innermost();
            const found = (try w.judge.next(io, &frame.reading)) orelse {
                if (w.pop(io)) |entry| return entry;
                continue;
            };
            const entered = found.entered and (w.enter(io, frame, found.entry.name()) catch |err| {
                if (found.returned) w.owed = found.entry;
                return err;
            });
            if (!found.returned) continue;
            if (!entered or !w.judge.options.contents_first) return found.entry;
            w.innermost().after = found.entry;
        }
        return null;
    }

    fn innermost(w: *const Walk) *Frame {
        return w.frames.items[w.frames.items.len - 1];
    }

    /// Goes into `name` of the directory at `frame`. False where it is not to be walked.
    fn enter(w: *Walk, io: Io, frame: *Frame, name: []const u8) NextError!bool {
        const entered = (try w.judge.descend(io, frame.dir.borrow().*, &frame.place, name)) orelse return false;
        try w.push(io, entered);
        return true;
    }

    /// Takes an entered directory, whether or not it can be kept.
    fn push(w: *Walk, io: Io, entered: Judge.Entered) Allocator.Error!void {
        var taken = entered;
        const frame = w.newFrame() catch |err| {
            if (taken.mark) |mark| w.judge.rules.?.popTo(mark);
            taken.dir.deinit(io);
            taken.place.deinit(w.judge.gpa);
            return err;
        };
        frame.* = .{ .dir = taken.dir.move(), .place = taken.place, .reading = undefined, .mark = taken.mark };
        frame.reading = .init(frame.dir.borrow().*, &frame.place);
        w.frames.appendAssumeCapacity(frame);
    }

    fn newFrame(w: *Walk) Allocator.Error!*Frame {
        try w.frames.ensureUnusedCapacity(w.judge.gpa, 1);
        return w.pool.create(w.judge.gpa);
    }

    /// Leaves the innermost directory: drops its ignore levels and closes it. Returns
    /// the directory itself where it was to come after what is below it.
    fn pop(w: *Walk, io: Io) ?Entry {
        const frame = w.frames.pop().?;
        defer w.pool.destroy(frame);
        if (frame.mark) |mark| w.judge.rules.?.popTo(mark);
        w.judge.path.shrinkRetainingCapacity(frame.place.prefix);
        frame.reading.deinit(w.judge.gpa);
        frame.dir.deinit(io);
        frame.place.deinit(w.judge.gpa);
        var entry = frame.after orelse return null;
        // The names below it may have moved the path.
        entry.path = w.judge.path.items;
        return entry;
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
    _ = @import("testing/contract_test.zig");
}
