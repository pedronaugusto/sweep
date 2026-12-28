//! Optional filesystem expansion. The matcher stays pure; the walk owns
//! directory handles and path buffers and takes Io on every blocking call.
const std = @import("std");
const aegis = @import("aegis");
const glob = @import("glob.zig");
const ignore = @import("ignore.zig");
const input = @import("input.zig");
const relative = @import("relative.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A borrowed matcher. A set's cache must be dedicated to this walk.
pub const Matcher = union(enum) {
    pattern: *const glob.Pattern,
    set: struct { set: *const glob.Set, cache: *glob.Set.Cache },
    /// Every path: a walk that only an ignore stack narrows.
    everything,

    fn matches(m: Matcher, path: []const u8, kind: glob.Kind) bool {
        return switch (m) {
            .pattern => |p| p.matches(path),
            .set => |s| s.set.any(s.cache, path, kind),
            .everything => true,
        };
    }
    fn leads(m: Matcher, dir: []const u8) bool {
        return switch (m) {
            .pattern => |p| p.leadsTo(dir),
            .set => |s| s.set.leadsTo(s.cache, dir),
            .everything => true,
        };
    }
    fn separator(m: Matcher) ?u8 {
        return switch (m) {
            .pattern => |p| p.options.syntax.separator,
            // A set of no entries has no separator of its own, and leads
            // nowhere by any.
            .set => |s| if (s.set.len().raw() == 0) '/' else s.set.separator,
            .everything => '/',
        };
    }
    /// The directories every match is below, spelled as the pattern spells
    /// them. Where another spelling matches too, by case or by composition
    /// (an ASCII name included: U+212A composes to `K`), only the `.` and
    /// `..` it starts with, which have one spelling.
    fn base(m: Matcher) []const u8 {
        return switch (m) {
            .pattern => |p| if (p.reading.fold or p.reading.nfc) relativeLead(p.base()) else p.base(),
            .set, .everything => "",
        };
    }
    /// Reads the paths that hold a `.` or `..` the matcher writes.
    fn reader(m: Matcher, gpa: Allocator) Allocator.Error!relative.Reader {
        var r: relative.Reader = .{};
        errdefer r.deinit(gpa);
        switch (m) {
            .pattern => |p| {
                const written: relative.Written = .{
                    .program = .{ .nodes = p.nodes, .classes = p.classes, .ranges = p.ranges, .reading = p.reading, .uses_start = p.uses_start, .cyclic = p.cyclic },
                    .live = p.live,
                };
                if (try relative.writes(gpa, written.program)) try r.add(gpa, written);
            },
            .set => |s| for (s.set.parts) |*part| {
                if (!part.relative.isEmpty()) try r.add(gpa, .{ .program = part.relative.program(), .live = part.relative.live });
            },
            .everything => {},
        }
        return r;
    }
};

/// Where the last `/`-separated component of `path` starts.
fn lastComponent(path: []const u8) usize {
    return if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
}

/// Whether `canonical` is `path` below `root` with no link followed, the
/// first two as the system spells them.
fn isBelow(canonical: []const u8, root: []const u8, path: []const u8) bool {
    // A root such as `/` ends in its separator.
    const at = if (root.len > 0 and Io.Dir.path.isSep(root[root.len - 1])) root.len - 1 else root.len;
    if (canonical.len != at + 1 + path.len) return false;
    if (!std.mem.eql(u8, canonical[0..at], root[0..at]) or !Io.Dir.path.isSep(canonical[at])) return false;
    for (canonical[at + 1 ..], path) |a, b| if (a != b and !(b == '/' and Io.Dir.path.isSep(a))) return false;
    return true;
}

/// The `.` and `..` components `base` starts with.
fn relativeLead(base: []const u8) []const u8 {
    var end: usize = 0;
    var at: usize = 0;
    var components = std.mem.splitScalar(u8, base, '/');
    while (components.next()) |component| {
        if (!relative.isRelative(component)) break;
        end = at + component.len;
        at = end + 1;
    }
    return base[0..end];
}

/// A filesystem glob expansion. `dir`, the matcher and its set cache are
/// borrowed and must outlive the walk. Paths use `/` on every platform.
pub const Walk = struct {
    /// Private: allocations and directory stack owned by this walk.
    gpa: Allocator,
    /// The directories open, outermost first. Each lives in `pool`, so it
    /// stays where it is while the stack grows: its handle has one owner,
    /// at one address.
    frames: std.ArrayList(*Frame) = .empty,
    pool: std.heap.MemoryPool(Frame) = .empty,
    path: std.ArrayList(u8) = .empty,
    /// The path the ignore stack is asked about, where it is not `path`.
    asked: std.ArrayList(u8) = .empty,
    /// The root as the system spells it, kept to follow links below an
    /// ignore stack.
    root: ?[]u8 = null,
    matcher: Matcher,
    /// Decides the paths that hold a `.` or `..`.
    reader: relative.Reader = .{},
    options: Options,
    /// In lexical order the matches read so far, sorted once `complete`.
    collected: ?Paths = null,
    complete: bool = false,
    index: usize = 0,

    /// Expansion policy, independent of the pattern dialect.
    pub const Options = struct {
        /// Follow directory symlinks; cycles through an ancestor are skipped.
        follow_symlinks: bool = false,
        /// Include hidden entries when the pattern permits them. False
        /// excludes hidden entries even if the pattern names them explicitly.
        hidden: bool = true,
        /// Return files alone rather than both files and directories.
        files_only: bool = false,
        /// Lexical ordering collects matches before returning the first one.
        order: enum { filesystem, lexical } = .filesystem,
        /// Ignore files, stacked as the walk goes: each directory's
        /// (`ignore.Options.file_names`) are read through the handle the
        /// walk holds as it enters, and dropped as it leaves, and an
        /// excluded entry is neither returned nor entered. The stack holds
        /// the caller's levels below them; it is borrowed, and asked by this
        /// walk alone while it runs.
        ignore: ?*ignore.Stack = null,
    };
    /// A path relative to `dir`, borrowed until the next call or deinit.
    pub const Entry = struct { path: []const u8, kind: glob.Kind };
    /// Opening, reading or allocating the expansion failed.
    pub const OpenError = Allocator.Error || Io.Dir.OpenError || Io.Dir.RealPathError || ignore.FileError || error{InvalidSeparator};
    /// Traversal failed; the walk remains valid and still needs deinit.
    /// Asked again it goes on past the entry it failed at, and in either
    /// order returns every match it had read.
    pub const NextError = OpenError || Io.Dir.Iterator.Error || Io.Dir.StatFileError;

    const Frame = struct {
        dir: OwnedDir,
        iterator: Io.Dir.Iterator,
        prefix: usize,
        /// How many `.` and `..` the path holds past the matcher's base.
        relatives: usize,
        /// How the walk came here.
        arrival: Arrival,
        /// What is looked at next.
        step: enum { here, above, entries } = .here,
        canonical: ?[]u8,
        /// The directory's path with its `.` and `..` resolved, by which the
        /// ignore stack knows it; null where the path holds none.
        own: ?[]u8,
        /// Where the ignore stack stood below this directory's files.
        mark: ignore.Mark,
    };

    const Arrival = enum {
        /// The caller's directory.
        root,
        /// By an entry of the directory above, which may be a link.
        entry,
        /// By `.` or `..`.
        relative,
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
        if (matcher.separator() != '/') return error.InvalidSeparator;
        var walk: Walk = .{ .gpa = gpa, .matcher = matcher, .options = options };
        errdefer walk.deinit(io);
        if (!matcher.leads("")) return walk;
        const root = try dir.openDir(io, ".", .{ .iterate = true });
        _ = try walk.push(io, root, "", .root);
        if (options.follow_symlinks and options.ignore != null) walk.root = try gpa.dupe(u8, walk.frames.items[0].canonical.?);
        walk.reader = try matcher.reader(gpa);
        // Open each base component separately, so no-follow also applies
        // to symlinks in the middle of the base.
        var components = std.mem.splitScalar(u8, matcher.base(), '/');
        while (components.next()) |component| {
            if (component.len == 0) continue;
            // No entry, so neither hidden nor ignored, and no link back to
            // an ancestor.
            const arrival: Arrival = if (relative.isRelative(component)) .relative else .entry;
            if (!options.hidden and component[0] == '.' and arrival == .entry) {
                walk.clear(io);
                return walk;
            }
            const above = walk.frames.items[0];
            try walk.extend(above, component);
            if (options.ignore) |stack| if (arrival == .entry and stack.match(try walk.askedPath(above, component), .dir).excluded) {
                walk.clear(io);
                return walk;
            };
            const parent = above.dir.borrow().*;
            const child = parent.openDir(io, component, .{ .iterate = true, .follow_symlinks = options.follow_symlinks }) catch |err| switch (input.noFollow(io, parent, component, options.follow_symlinks, err)) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                    walk.clear(io);
                    return walk;
                },
                else => return err,
            };
            if (!try walk.push(io, child, component, arrival)) {
                walk.clear(io);
                return walk;
            }
            // The base is invariant: ancestors need not be enumerated, but
            // their ignore files still apply below them.
            const current = walk.frames.pop().?;
            current.mark = above.mark;
            // Only the base leads here, so the matcher reads its `.` and
            // `..` as it reads any name.
            current.relatives = 0;
            while (walk.frames.items.len > 0) walk.close(io, walk.frames.pop().?);
            walk.frames.appendAssumeCapacity(current);
        }
        return walk;
    }

    /// Releases every owned directory and buffer. The caller's root stays open.
    pub fn deinit(w: *Walk, io: Io) void {
        w.clear(io);
        w.frames.deinit(w.gpa);
        w.pool.deinit(w.gpa);
        w.path.deinit(w.gpa);
        w.asked.deinit(w.gpa);
        w.reader.deinit(w.gpa);
        if (w.root) |name| w.gpa.free(name);
        if (w.collected) |*paths| paths.deinit();
        w.* = undefined;
    }

    /// Returns the next match, pruning directories that cannot lead to one.
    pub fn next(w: *Walk, io: Io) NextError!?Entry {
        if (w.options.order == .filesystem) return w.nextRaw(io);
        if (w.collected == null) w.collected = .{ .gpa = w.gpa };
        const paths = &w.collected.?;
        if (!w.complete) {
            while (try w.nextRaw(io)) |entry| try paths.add(entry);
            paths.sort();
            w.complete = true;
        }
        const entries = paths.entries.items;
        if (w.index == entries.len) return null;
        const entry = entries[w.index];
        w.index += 1;
        return entry;
    }

    fn nextRaw(w: *Walk, io: Io) NextError!?Entry {
        while (w.frames.items.len > 0) {
            const frame = w.frames.items[w.frames.items.len - 1];
            if (w.relativeStep(frame)) |component| {
                if (try w.stepThrough(io, frame, component)) |entry| return entry;
                continue;
            }
            const item = (try frame.iterator.next(io)) orelse {
                w.pop(io);
                continue;
            };
            if (!w.options.hidden and item.name[0] == '.') continue;
            try w.extend(frame, item.name);
            var kind = item.kind;
            if (kind == .unknown or (kind == .sym_link and w.options.follow_symlinks)) {
                // A link to a name no file can have, one too long most of all, leads nowhere. std's stat has no error of
                // its own for that everywhere; what else is wrong is for it to say.
                if (w.options.follow_symlinks) frame.dir.borrow().access(io, item.name, .{}) catch |err| switch (err) {
                    error.NameTooLong, error.BadPathName => continue,
                    error.Canceled => return error.Canceled,
                    else => {},
                };
                const stat = frame.dir.borrow().statFile(io, item.name, .{ .follow_symlinks = w.options.follow_symlinks }) catch |err| switch (err) {
                    // A link that leads nowhere: to no name, through a
                    // name that is a file, or to itself.
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                    else => return err,
                };
                kind = stat.kind;
            }
            const directory = kind == .directory;
            const entry: Entry = .{ .path = w.path.items, .kind = if (directory) .dir else .file };
            const answer: relative.Reader.Answer = if (frame.relatives > 0) w.reader.ask(entry.path, directory) else .{
                .matches = (!directory or !w.options.files_only) and w.matcher.matches(entry.path, entry.kind),
                .leads = directory and w.matcher.leads(entry.path),
            };
            const matched = answer.matches and (!directory or !w.options.files_only);
            // The ignore files are asked only about what would be returned
            // or entered.
            if (!matched and !answer.leads) continue;
            if (w.options.ignore) |stack| if (stack.match(try w.askedPath(frame, item.name), entry.kind).excluded) continue;
            if (answer.leads) {
                const child = frame.dir.borrow().openDir(io, item.name, .{ .iterate = true, .follow_symlinks = w.options.follow_symlinks }) catch |err| switch (input.noFollow(io, frame.dir.borrow().*, item.name, w.options.follow_symlinks, err)) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => if (matched) return entry else continue,
                    else => return err,
                };
                _ = try w.push(io, child, item.name, .entry);
            }
            if (matched) return entry;
        }
        return null;
    }

    /// The `.` or `..` to step to from `frame` before its entries are read,
    /// or null once both were taken or the matcher writes no more of them.
    fn relativeStep(w: *const Walk, frame: *Frame) ?[]const u8 {
        if (frame.relatives >= w.reader.most) return null;
        switch (frame.step) {
            .here => {
                frame.step = .above;
                return ".";
            },
            .above => {
                frame.step = .entries;
                return "..";
            },
            .entries => return null,
        }
    }

    /// Steps from `frame` to `component`, a `.` or `..`, where the matcher
    /// writes it there, and returns it where a match ends there.
    fn stepThrough(w: *Walk, io: Io, frame: *Frame, component: []const u8) NextError!?Entry {
        try w.extend(frame, component);
        const answer = w.reader.ask(w.path.items, true);
        const entry: ?Entry = if (answer.matches and !w.options.files_only) .{ .path = w.path.items, .kind = .dir } else null;
        if (!answer.leads) return entry;
        const child = frame.dir.borrow().openDir(io, component, .{ .iterate = true, .follow_symlinks = w.options.follow_symlinks }) catch |err| switch (err) {
            error.FileNotFound => return entry,
            else => return err,
        };
        _ = try w.push(io, child, component, .relative);
        return entry;
    }

    /// Makes `path` the path of `name` in `frame`.
    fn extend(w: *Walk, frame: *const Frame, name: []const u8) Allocator.Error!void {
        w.path.shrinkRetainingCapacity(frame.prefix);
        if (frame.prefix > 0) try w.path.append(w.gpa, '/');
        try w.path.appendSlice(w.gpa, name);
    }

    /// The path the ignore stack is asked about for `name` in `frame`,
    /// `path` being its path in the walk.
    fn askedPath(w: *Walk, frame: *const Frame, name: []const u8) Allocator.Error![]const u8 {
        const own = frame.own orelse return w.path.items;
        w.asked.clearRetainingCapacity();
        try w.asked.appendSlice(w.gpa, own);
        if (own.len > 0) try w.asked.append(w.gpa, '/');
        try w.asked.appendSlice(w.gpa, name);
        return w.asked.items;
    }

    /// `Frame.own` of the directory `component` leads to from `frame`. A
    /// `..` takes the last name off, unless there is none or it was a link,
    /// whose parent is elsewhere: then it stays.
    fn ownPath(w: *Walk, frame: *const Frame, component: []const u8, arrival: Arrival) Allocator.Error!?[]u8 {
        if (arrival == .entry) return if (frame.own == null) null else try w.gpa.dupe(u8, try w.askedPath(frame, component));
        const own: []const u8 = frame.own orelse w.path.items[0..frame.prefix];
        if (std.mem.eql(u8, component, ".")) return try w.gpa.dupe(u8, own);
        const last = lastComponent(own);
        const named = own.len > 0 and !relative.isRelative(own[last..]) and (w.root == null or isBelow(frame.canonical.?, w.root.?, own));
        if (named) return try w.gpa.dupe(u8, own[0..last -| 1]);
        return try std.mem.concat(w.gpa, u8, &.{ own, if (own.len > 0) "/" else "", ".." });
    }

    /// Takes `dir`, which `component` of the innermost frame's directory
    /// opened and `path` ends in: a frame's from here, or closed. False when
    /// an entry, which may be a link, led back to a directory the walk came
    /// through since its last `.` or `..`.
    fn push(w: *Walk, io: Io, dir: Io.Dir, component: []const u8, arrival: Arrival) OpenError!bool {
        var held = false;
        errdefer if (!held) dir.close(io);
        var canonical: ?[]u8 = null;
        errdefer if (!held) if (canonical) |name| w.gpa.free(name);
        if (w.options.follow_symlinks) {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try dir.realPath(io, &buffer);
            var at = if (arrival == .entry) w.frames.items.len else 0;
            while (at > 0) {
                at -= 1;
                const ancestor = w.frames.items[at];
                if (std.mem.eql(u8, ancestor.canonical.?, buffer[0..len])) {
                    dir.close(io);
                    return false;
                }
                // The pattern itself led back here, and does so no more
                // often than it says.
                if (ancestor.arrival == .relative) break;
            }
            canonical = try w.gpa.dupe(u8, buffer[0..len]);
        }
        var own: ?[]u8 = null;
        errdefer if (!held) if (own) |name| w.gpa.free(name);
        var relatives: usize = 0;
        if (arrival != .root) {
            const above = w.frames.items[w.frames.items.len - 1];
            relatives = above.relatives + @intFromBool(arrival == .relative);
            if (w.options.ignore != null) own = try w.ownPath(above, component, arrival);
        }
        try w.frames.ensureUnusedCapacity(w.gpa, 1);
        const frame = try w.pool.create(w.gpa);
        // The frame owns `dir` from here.
        const mark: ignore.Mark = if (w.options.ignore) |stack| stack.mark() else @fromBackingInt(@intCast(0));
        const prefix = w.path.items.len;
        frame.* = .{ .dir = .init(dir), .iterator = dir.iterate(), .prefix = prefix, .relatives = relatives, .arrival = arrival, .canonical = canonical, .own = own, .mark = mark };
        w.frames.appendAssumeCapacity(frame);
        held = true;
        if (w.options.ignore) |stack| {
            stack.walked = true;
            defer stack.walked = false;
            stack.addDirectory(io, dir, own orelse w.path.items) catch |err| {
                // A directory whose files could not all be read is not
                // walked: its entries would be decided without a level.
                w.pop(io);
                return err;
            };
        }
        return true;
    }
    fn pop(w: *Walk, io: Io) void {
        const frame = w.frames.pop().?;
        if (w.options.ignore) |stack| stack.popTo(frame.mark);
        w.close(io, frame);
    }
    /// Closes a frame taken off the stack, its ignore levels left as they are.
    fn close(w: *Walk, io: Io, frame: *Frame) void {
        frame.dir.deinit(io);
        if (frame.canonical) |name| w.gpa.free(name);
        if (frame.own) |name| w.gpa.free(name);
        w.pool.destroy(frame);
    }
    fn clear(w: *Walk, io: Io) void {
        while (w.frames.items.len > 0) w.pop(io);
    }
};

/// A directory handle with one owner, closed once: aegis's `own.Dir`.
const OwnedDir = aegis.own.Dir;

/// Owned expansion results. Paths stay valid until deinit.
pub const Paths = struct {
    /// Private: each entry's path is an allocation from gpa.
    gpa: Allocator,
    entries: std.ArrayList(Walk.Entry) = .empty,
    /// Releases all paths and the list.
    pub fn deinit(p: *Paths) void {
        for (p.entries.items) |entry| p.gpa.free(entry.path);
        p.entries.deinit(p.gpa);
        p.* = undefined;
    }
    /// All matches, borrowed until deinit.
    pub fn items(p: *const Paths) []const Walk.Entry {
        return p.entries.items;
    }
    fn add(p: *Paths, entry: Walk.Entry) Allocator.Error!void {
        const path = try p.gpa.dupe(u8, entry.path);
        errdefer p.gpa.free(path);
        try p.entries.append(p.gpa, .{ .path = path, .kind = entry.kind });
    }
    fn sort(p: *Paths) void {
        std.mem.sortUnstable(Walk.Entry, p.entries.items, {}, struct {
            fn less(_: void, a: Walk.Entry, b: Walk.Entry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
    }
};

/// Expands a Pattern or Set against a directory, with caller-owned results.
pub fn expand(gpa: Allocator, io: Io, dir: Io.Dir, matcher: Matcher, options: Walk.Options) Walk.NextError!Paths {
    var unsorted = options;
    unsorted.order = .filesystem;
    var walk = try Walk.open(gpa, io, dir, matcher, unsorted);
    defer walk.deinit(io);
    var paths: Paths = .{ .gpa = gpa };
    errdefer paths.deinit();
    while (try walk.next(io)) |entry| try paths.add(entry);
    if (options.order == .lexical) paths.sort();
    return paths;
}

test {
    _ = relative;
    _ = @import("testing/walk_test.zig");
    _ = @import("testing/contract_test.zig");
}
