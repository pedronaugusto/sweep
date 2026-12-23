//! Optional filesystem expansion. The matcher stays pure; the walk owns
//! directory handles and path buffers and takes Io on every blocking call.
const std = @import("std");
const aegis = @import("aegis");
const glob = @import("glob.zig");
const ignore = @import("ignore.zig");
const input = @import("input.zig");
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
};

/// Whether `component` names a directory by where a walk stands, not an
/// entry.
fn isRelative(component: []const u8) bool {
    return std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..");
}

/// The `.` and `..` components `base` starts with.
fn relativeLead(base: []const u8) []const u8 {
    var end: usize = 0;
    var at: usize = 0;
    var components = std.mem.splitScalar(u8, base, '/');
    while (components.next()) |component| {
        if (!isRelative(component)) break;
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
    matcher: Matcher,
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
        canonical: ?[]u8,
        /// Where the ignore stack stood below this directory's files.
        mark: ignore.Mark,
    };

    /// Opens a walk, starting at the base of a pattern that matches names
    /// as spelled, at the `.` and `..` that one folding case or composing
    /// starts with, and at `dir` for any other matcher.
    /// Only `/` path separators are valid for filesystem expansion.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, matcher: Matcher, options: Options) OpenError!Walk {
        if (matcher.separator() != '/') return error.InvalidSeparator;
        var walk: Walk = .{ .gpa = gpa, .matcher = matcher, .options = options };
        errdefer walk.deinit(io);
        if (!matcher.leads("")) return walk;
        const root = try dir.openDir(io, ".", .{ .iterate = true });
        _ = try walk.push(io, root, 0, false);
        // Open each base component separately, so no-follow also applies
        // to symlinks in the middle of the base.
        var components = std.mem.splitScalar(u8, matcher.base(), '/');
        while (components.next()) |component| {
            if (component.len == 0) continue;
            // No entry, so neither hidden nor ignored, and no link back to
            // an ancestor.
            const relative = isRelative(component);
            if (!options.hidden and component[0] == '.' and !relative) {
                walk.clear(io);
                return walk;
            }
            if (walk.path.items.len > 0) try walk.path.append(gpa, '/');
            try walk.path.appendSlice(gpa, component);
            if (options.ignore) |stack| if (!relative and stack.match(walk.path.items, .dir).excluded) {
                walk.clear(io);
                return walk;
            };
            const parent = walk.frames.items[walk.frames.items.len - 1].dir.borrow().*;
            const child = parent.openDir(io, component, .{ .iterate = true, .follow_symlinks = options.follow_symlinks }) catch |err| switch (input.noFollow(io, parent, component, options.follow_symlinks, err)) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                    walk.clear(io);
                    return walk;
                },
                else => return err,
            };
            if (!try walk.push(io, child, walk.path.items.len, !relative)) {
                walk.clear(io);
                return walk;
            }
            // The base is invariant: ancestors need not be enumerated, but
            // their ignore files still apply below them.
            const current = walk.frames.pop().?;
            current.mark = walk.frames.items[0].mark;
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
            const item = (try frame.iterator.next(io)) orelse {
                w.pop(io);
                continue;
            };
            if (!w.options.hidden and item.name[0] == '.') continue;
            w.path.shrinkRetainingCapacity(frame.prefix);
            if (frame.prefix > 0) try w.path.append(w.gpa, '/');
            try w.path.appendSlice(w.gpa, item.name);
            var kind = item.kind;
            if (kind == .unknown or (kind == .sym_link and w.options.follow_symlinks)) {
                const stat = frame.dir.borrow().statFile(io, item.name, .{ .follow_symlinks = w.options.follow_symlinks }) catch |err| switch (err) {
                    error.FileNotFound, error.SymLinkLoop => continue,
                    else => return err,
                };
                kind = stat.kind;
            }
            const directory = kind == .directory;
            const entry: Entry = .{ .path = w.path.items, .kind = if (directory) .dir else .file };
            const matched = (!directory or !w.options.files_only) and w.matcher.matches(entry.path, entry.kind);
            const leads = directory and w.matcher.leads(entry.path);
            // The ignore files are asked only about what would be returned
            // or entered.
            if (!matched and !leads) continue;
            if (w.options.ignore) |stack| if (stack.match(entry.path, entry.kind).excluded) continue;
            if (leads) {
                const child = frame.dir.borrow().openDir(io, item.name, .{ .iterate = true, .follow_symlinks = w.options.follow_symlinks }) catch |err| switch (input.noFollow(io, frame.dir.borrow().*, item.name, w.options.follow_symlinks, err)) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => if (matched) return entry else continue,
                    else => return err,
                };
                _ = try w.push(io, child, w.path.items.len, true);
            }
            if (matched) return entry;
        }
        return null;
    }

    /// Takes `dir`: a frame's from here, or closed. False when an `entry`,
    /// which may be a link, led back to a directory the walk stands in.
    fn push(w: *Walk, io: Io, dir: Io.Dir, prefix: usize, entry: bool) OpenError!bool {
        var held = false;
        errdefer if (!held) dir.close(io);
        var canonical: ?[]u8 = null;
        errdefer if (!held) if (canonical) |name| w.gpa.free(name);
        if (w.options.follow_symlinks) {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try dir.realPath(io, &buffer);
            if (entry) for (w.frames.items) |ancestor| if (std.mem.eql(u8, ancestor.canonical.?, buffer[0..len])) {
                dir.close(io);
                return false;
            };
            canonical = try w.gpa.dupe(u8, buffer[0..len]);
        }
        try w.frames.ensureUnusedCapacity(w.gpa, 1);
        const frame = try w.pool.create(w.gpa);
        // The frame owns `dir` from here.
        const mark: ignore.Mark = if (w.options.ignore) |stack| stack.mark() else @fromBackingInt(@intCast(0));
        frame.* = .{ .dir = .init(dir), .iterator = dir.iterate(), .prefix = prefix, .canonical = canonical, .mark = mark };
        w.frames.appendAssumeCapacity(frame);
        held = true;
        if (w.options.ignore) |stack| {
            stack.walked = true;
            defer stack.walked = false;
            stack.addDirectory(io, dir, w.path.items[0..prefix]) catch |err| {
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
    _ = @import("testing/walk_test.zig");
    _ = @import("testing/contract_test.zig");
}
