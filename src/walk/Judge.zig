//! What a walk decides, whoever reads its directories: what a name is, whether
//! it is returned, whether it is entered, and where an entered directory
//! stands. Holds the path being decided about; opens directories and closes
//! those it refuses, and leaves the open ones to its walk.
const Judge = @This();
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const glob = @import("../glob.zig");
const ignore = @import("../ignore.zig");
const input = @import("../input.zig");
const relative = @import("../relative.zig");
const system = @import("../system.zig");
const options_mod = @import("options.zig");
const Listing = @import("Listing.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Entry = options_mod.Entry;
const Matcher = options_mod.Matcher;
const OpenError = options_mod.OpenError;
const NextError = options_mod.NextError;
const Failure = options_mod.Failure;

gpa: Allocator,
matcher: Matcher,
options: options_mod.Options,
/// The ignore stack asked: `Options.ignore`, or one task's own.
rules: ?*ignore.Stack,
/// Decides the paths that hold a `.` or `..`.
reader: relative.Reader,
path: std.ArrayList(u8) = .empty,
/// The path the ignore stack is asked about, where it is not `path`.
asked: std.ArrayList(u8) = .empty,
/// The directory the ignore stack's paths are relative to as the system
/// spells it, kept to follow links below one.
root: ?[]u8 = null,
/// The file system of the directory given, kept to stay on it.
device: ?system.Device = null,

/// Where a directory stands in a walk. The walk keeps it where it is while
/// anything below it is walked.
pub const Place = struct {
    /// The directory it was entered from, or null where the walk starts.
    above: ?*const Place,
    /// The length of its path.
    prefix: usize,
    /// The number of names in its path.
    depth: usize = 0,
    /// How many `.` and `..` the path holds past the matcher's base.
    relatives: usize = 0,
    /// How the walk came here.
    arrival: Arrival,
    /// As the system spells it, where links are followed.
    canonical: ?[]u8 = null,
    /// The directory's path with its `.` and `..` resolved, by which the
    /// ignore stack knows it; null where that is its path in the walk.
    own: ?[]u8 = null,

    pub fn deinit(place: *Place, gpa: Allocator) void {
        if (place.canonical) |name| gpa.free(name);
        if (place.own) |name| gpa.free(name);
        place.* = undefined;
    }
};

const Arrival = enum {
    /// The caller's directory.
    root,
    /// By an entry of the directory above, which may be a link.
    entry,
    /// By `.` or `..`.
    relative,

    fn of(name: []const u8) Arrival {
        return if (relative.isRelative(name)) .relative else .entry;
    }
};

/// A directory being read: lent its handle and its place by the walk.
pub const Reading = struct {
    dir: aegis.own.Unowned(Io.Dir),
    place: *const Place,
    /// What is looked at next.
    step: enum { here, above, names } = .here,
    listing: Listing,

    pub fn init(dir: Io.Dir, place: *const Place) Reading {
        return .{ .dir = .of(dir), .place = place, .listing = .init(dir) };
    }

    pub fn deinit(reading: *Reading, gpa: Allocator) void {
        reading.listing.deinit(gpa);
        reading.* = undefined;
    }
};

/// A name that is returned, entered or both.
pub const Found = struct {
    /// Its path is `Judge.path`.
    entry: Entry,
    returned: bool,
    entered: bool,
};

/// An open directory the walk goes into.
pub const Entered = struct {
    dir: aegis.own.Dir,
    place: Place,
    /// Where the ignore stack stood below this directory's files, where one
    /// is asked.
    mark: ?ignore.Mark = null,
};

pub fn init(gpa: Allocator, matcher: Matcher, options: options_mod.Options) Allocator.Error!Judge {
    return .{ .gpa = gpa, .matcher = matcher, .options = options, .rules = options.ignore, .reader = try readerOf(gpa, matcher) };
}

/// A judge that decides as `j` does once `j` has started, for another task: it
/// shares nothing with it but what the caller lent.
pub fn fork(j: *const Judge, matcher: Matcher, rules: ?*ignore.Stack) Allocator.Error!Judge {
    var other: Judge = try .init(j.gpa, matcher, j.options);
    errdefer other.deinit();
    other.rules = rules;
    other.device = j.device;
    if (j.root) |name| other.root = try j.gpa.dupe(u8, name);
    return other;
}

pub fn deinit(j: *Judge) void {
    j.reader.deinit(j.gpa);
    j.path.deinit(j.gpa);
    j.asked.deinit(j.gpa);
    if (j.root) |name| j.gpa.free(name);
    j.* = undefined;
}

/// Opens the directory the walk starts at: `dir`, or the base every match is
/// below. Null where nothing can be found.
pub fn start(j: *Judge, io: Io, dir: Io.Dir) OpenError!?Entered {
    if (!leads(j.matcher, "")) return null;
    if (j.rules) |stack| if (stack.excludesTree()) return null;
    var root: aegis.own.Dir = .init(dir.openDir(io, ".", .{ .iterate = true }) catch |err| {
        try j.failed(.open, err);
        return null;
    });
    var at = (try j.enter(io, &root, null, "")) orelse return null;
    errdefer j.leave(io, &at);
    // Open each base component separately, so no-follow also applies
    // to symlinks in the middle of the base.
    var components = std.mem.splitScalar(u8, baseOf(j.matcher), '/');
    while (at.place.depth < j.options.depth.greatest) {
        const component = components.next() orelse {
            var started = at;
            started.dir = at.dir.move();
            return started;
        };
        if (component.len == 0) continue;
        var below = (try j.stepBase(io, &at, component)) orelse break;
        // The base is invariant: ancestors need not be enumerated, but
        // their ignore files still apply below them.
        below.mark = at.mark;
        at.dir.deinit(io);
        at.place.deinit(j.gpa);
        below.place.above = null;
        // Only the base leads here, so the matcher reads its `.` and
        // `..` as it reads any name.
        below.place.relatives = 0;
        at = below;
    }
    j.leave(io, &at);
    return null;
}

fn stepBase(j: *Judge, io: Io, above: *Entered, component: []const u8) OpenError!?Entered {
    const parent = above.dir.borrow().*;
    try j.extend(&above.place, component);
    // `.` and `..` are no entries, so neither hidden nor ignored, and no link
    // back to an ancestor.
    if (Arrival.of(component) == .entry) {
        if (!j.options.hidden and component[0] == '.') return null;
        if (j.rules) |stack| if (stack.match(try j.askedPath(&above.place, component), .dir).excluded) return null;
        if (try j.hiddenByAttribute(io, parent, component)) return null;
        if (!try j.guidedInto(io, parent, component, above.place.depth + 1)) return null;
    }
    return j.descend(io, parent, &above.place, component);
}

/// What the guide says of a base directory, which no listing told of.
fn guidedInto(j: *Judge, io: Io, parent: Io.Dir, component: []const u8, depth: usize) OpenError!bool {
    const guide = j.options.guide orelse return true;
    const ask = guide.vtable.enter orelse return true;
    var link = false;
    if (j.options.follow_symlinks) {
        const stat = parent.statFile(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // The open that follows says what is wrong.
            error.Canceled => return error.Canceled,
            else => return true,
        };
        link = stat.kind == .sym_link;
    }
    return ask(guide.context, .{ .path = j.path.items, .kind = .dir, .file_kind = .directory, .link = link, .depth = depth });
}

/// The next name of `reading` that is returned or entered, or null once the
/// directory has no more.
pub fn next(j: *Judge, io: Io, reading: *Reading) NextError!?Found {
    while (true) {
        if (j.relativeStep(reading)) |component| {
            if (try j.lookThrough(reading.place, component)) |found| return found;
            continue;
        }
        const listed = reading.listing.next(j.gpa, io, j.options.order) catch |err| {
            j.path.shrinkRetainingCapacity(reading.place.prefix);
            try j.failed(.read, err);
            continue;
        };
        const name = listed orelse return null;
        if (try j.look(io, reading, name)) |found| return found;
    }
}

/// Opens `name`, whose path is `path`, in `parent` and goes into it. Null
/// where it is no directory any more, or one not to be walked.
pub fn descend(j: *Judge, io: Io, parent: Io.Dir, above: *const Place, name: []const u8) OpenError!?Entered {
    var dir: aegis.own.Dir = .init((try j.openChild(io, parent, name)) orelse return null);
    return j.enter(io, &dir, above, name);
}

/// The directory `name` in `parent`, for the caller to close.
pub fn openChild(j: *Judge, io: Io, parent: Io.Dir, name: []const u8) OpenError!?Io.Dir {
    const follow = j.options.follow_symlinks;
    return parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = follow }) catch |err| switch (input.noFollow(io, parent, name, follow, err)) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
        else => |failure| {
            try j.failed(.open, failure);
            return null;
        },
    };
}

/// Goes into `dir`, which `name` of the directory at `above` opened and `path`
/// is the path of: its handle is the result's, or closed. Reads its ignore files onto the
/// stack. Null where it is not to be walked.
fn enter(j: *Judge, io: Io, dir: *aegis.own.Dir, above: ?*const Place, name: []const u8) OpenError!?Entered {
    var place = (try j.settle(io, dir, above, name)) orelse return null;
    const stack = j.rules orelse return .{ .dir = dir.move(), .place = place };
    const mark = stack.mark();
    stack.addWalked(io, dir.borrow().*, place.own orelse j.path.items) catch |err| {
        // A directory whose files could not all be read is not
        // walked: its entries would be decided without a level.
        dir.deinit(io);
        place.deinit(j.gpa);
        try j.failed(.ignore_files, err);
        return null;
    };
    return .{ .dir = dir.move(), .place = place, .mark = mark };
}

/// Takes back an entering: drops the ignore levels, then closes.
pub fn leave(j: *Judge, io: Io, at: *Entered) void {
    if (at.mark) |mark| j.rules.?.popTo(mark);
    at.dir.deinit(io);
    at.place.deinit(j.gpa);
}

/// Makes `path` the path of a directory another judge found.
pub fn standAt(j: *Judge, path: []const u8) Allocator.Error!void {
    j.path.clearRetainingCapacity();
    try j.path.appendSlice(j.gpa, path);
}

/// Where `dir` stands, opened from `name` at `above`. Null, and `dir` closed,
/// where it is on another file system, where an entry, which may be a link, led back to a directory
/// the walk came through since its last `.` or `..`, and after a failure.
pub fn settle(j: *Judge, io: Io, dir: *aegis.own.Dir, above: ?*const Place, name: []const u8) OpenError!?Place {
    const place = j.arrive(io, dir.borrow().*, above, name) catch |err| {
        dir.deinit(io);
        try j.failed(.open, err);
        return null;
    };
    if (place == null) dir.deinit(io);
    return place;
}

fn arrive(j: *Judge, io: Io, dir: Io.Dir, above: ?*const Place, name: []const u8) OpenError!?Place {
    var place: Place = .{ .above = above, .prefix = j.path.items.len, .arrival = if (above == null) .root else .of(name) };
    errdefer place.deinit(j.gpa);
    if (j.options.same_file_system) {
        const here = try system.device(io, dir);
        if (above == null) {
            j.device = here;
        } else if (here != j.device.?) return null;
    }
    if (j.options.follow_symlinks) {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const canonical = buffer[0..try dir.realPath(io, &buffer)];
        if (place.arrival == .entry and isAncestor(above, canonical)) return null;
        place.canonical = try j.gpa.dupe(u8, canonical);
        if (above == null) if (j.rules) |stack| {
            j.root = try j.gpa.dupe(u8, topOf(canonical, stack.tree));
        };
    }
    if (above) |from| {
        place.depth = from.depth + 1;
        place.relatives = from.relatives + @intFromBool(place.arrival == .relative);
        if (j.rules != null) place.own = try j.ownPath(from, name, place.arrival);
    } else if (j.rules) |stack| {
        if (stack.tree.len > 0) place.own = try j.gpa.dupe(u8, stack.tree);
    }
    return place;
}

/// Whether the walk came through the directory the system spells `canonical`
/// since its last `.` or `..`.
fn isAncestor(above: ?*const Place, canonical: []const u8) bool {
    var at = above;
    while (at) |place| : (at = place.above) {
        if (std.mem.eql(u8, place.canonical.?, canonical)) return true;
        // The pattern itself led back here, and does so no more
        // often than it says.
        if (place.arrival == .relative) return false;
    }
    return false;
}

/// The `.` or `..` to step to from `reading` before its names are read,
/// or null once both were taken or the matcher writes no more of them.
fn relativeStep(j: *const Judge, reading: *Reading) ?[]const u8 {
    if (reading.place.relatives >= j.reader.most) return null;
    switch (reading.step) {
        .here => {
            reading.step = .above;
            return ".";
        },
        .above => {
            reading.step = .names;
            return "..";
        },
        .names => return null,
    }
}

/// `component`, a `.` or `..`, where the matcher writes it there: returned
/// where a match ends in it, entered where one goes on.
fn lookThrough(j: *Judge, place: *const Place, component: []const u8) Allocator.Error!?Found {
    try j.extend(place, component);
    const answer = j.reader.ask(j.path.items, true);
    const depth = place.depth + 1;
    const found: Found = .{
        .entry = .{ .path = j.path.items, .kind = .dir, .file_kind = .directory, .link = false, .depth = depth },
        .returned = answer.matches and !j.options.files_only and depth >= j.options.depth.least,
        .entered = answer.leads and depth < j.options.depth.greatest,
    };
    return if (found.returned or found.entered) found else null;
}

/// What the walk does with a name of the directory it reads, or null where it passes over it.
fn look(j: *Judge, io: Io, reading: *const Reading, listed: options_mod.Sibling) NextError!?Found {
    if (!j.options.hidden and listed.name[0] == '.') return null;
    const place = reading.place;
    const dir = reading.dir.get();
    try j.extend(place, listed.name);
    const seen = (j.kindOf(io, dir, listed) catch |err| {
        try j.failed(.look, err);
        return null;
    }) orelse return null;
    const directory = seen.kind == .directory;
    const entry: Entry = .{ .path = j.path.items, .kind = if (directory) .dir else .file, .file_kind = seen.kind, .link = seen.link, .depth = place.depth + 1 };
    const wanted = !directory or !j.options.files_only;
    const answer: relative.Reader.Answer = if (place.relatives > 0) j.reader.ask(entry.path, directory) else .{
        .matches = wanted and matches(j.matcher, entry.path, entry.kind),
        .leads = directory and leads(j.matcher, entry.path),
    };
    var found: Found = .{
        .entry = entry,
        .returned = answer.matches and wanted and entry.depth >= j.options.depth.least,
        .entered = answer.leads and entry.depth < j.options.depth.greatest,
    };
    // The ignore files, the system and the guide are asked only about what
    // would be returned or entered, the cheapest first.
    if (!found.returned and !found.entered) return null;
    if (j.rules) |stack| if (stack.match(try j.askedPath(place, listed.name), entry.kind).excluded) return null;
    if (try j.hiddenByAttribute(io, dir, listed.name)) return null;
    if (found.entered) if (j.options.guide) |guide| if (guide.vtable.enter) |ask| {
        found.entered = ask(guide.context, entry);
    };
    return if (found.returned or found.entered) found else null;
}

const Seen = struct { kind: Io.File.Kind, link: bool };

/// What a listed name is, a followed link what it leads to. Null for one that
/// is gone and for a followed link that leads nowhere.
fn kindOf(j: *const Judge, io: Io, dir: Io.Dir, listed: options_mod.Sibling) NextError!?Seen {
    var kind = listed.kind;
    if (kind == .unknown) kind = (try statKind(io, dir, listed.name, false)) orelse return null;
    if (kind != .sym_link or !j.options.follow_symlinks) return .{ .kind = kind, .link = kind == .sym_link };
    // A link to a name no file can have, one too long most of all, leads nowhere. std's stat has no error of
    // its own for that but on Windows, where `access` has none; what else is wrong is for it to say.
    if (builtin.target.os.tag != .windows) dir.access(io, listed.name, .{}) catch |err| switch (err) {
        error.NameTooLong, error.BadPathName => return null,
        error.Canceled => return error.Canceled,
        else => {},
    };
    return .{ .kind = (try statKind(io, dir, listed.name, true)) orelse return null, .link = true };
}

fn statKind(io: Io, dir: Io.Dir, name: []const u8, follow: bool) NextError!?Io.File.Kind {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = follow }) catch |err| switch (err) {
        // A link that leads nowhere: to no name, through a name that is a
        // file, to itself, or to a name no file can have.
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.BadPathName => return null,
        else => return err,
    };
    return stat.kind;
}

/// Whether the walk hides `name` for its attribute. One that cannot be asked is
/// a failure, and passed over like any other.
fn hiddenByAttribute(j: *Judge, io: Io, dir: Io.Dir, name: []const u8) OpenError!bool {
    if (j.options.hidden or !j.options.hidden_attribute) return false;
    return system.isHidden(io, dir, name) catch |err| {
        try j.failed(.look, err);
        return true;
    };
}

/// Tells the guide of a failure at `path`. Returns it where the call is to end with it.
pub fn failed(j: *const Judge, action: Failure.Action, err: anytype) @TypeOf(err)!void {
    const failure: NextError = err;
    // Neither is about a path.
    if (failure == error.OutOfMemory or failure == error.Canceled) return err;
    const guide = j.options.guide orelse return err;
    const ask = guide.vtable.failed orelse return err;
    return switch (ask(guide.context, .{ .path = j.path.items, .err = failure, .action = action })) {
        .fail => err,
        .skip => {},
    };
}

/// Makes `path` the path of `name` at `place`.
fn extend(j: *Judge, place: *const Place, name: []const u8) Allocator.Error!void {
    j.path.shrinkRetainingCapacity(place.prefix);
    if (place.prefix > 0) try j.path.append(j.gpa, '/');
    try j.path.appendSlice(j.gpa, name);
}

/// The path the ignore stack is asked about for `name` at `place`,
/// `path` being its path in the walk.
fn askedPath(j: *Judge, place: *const Place, name: []const u8) Allocator.Error![]const u8 {
    const own = place.own orelse return j.path.items;
    j.asked.clearRetainingCapacity();
    try j.asked.appendSlice(j.gpa, own);
    if (own.len > 0) try j.asked.append(j.gpa, '/');
    try j.asked.appendSlice(j.gpa, name);
    return j.asked.items;
}

/// `Place.own` of the directory `name` leads to from `place`. A
/// `..` takes the last name off, unless there is none or it was a link,
/// whose parent is elsewhere: then it stays.
fn ownPath(j: *Judge, place: *const Place, name: []const u8, arrival: Arrival) Allocator.Error!?[]u8 {
    if (arrival == .entry) return if (place.own == null) null else try j.gpa.dupe(u8, try j.askedPath(place, name));
    const own: []const u8 = place.own orelse j.path.items[0..place.prefix];
    if (std.mem.eql(u8, name, ".")) return try j.gpa.dupe(u8, own);
    const last = lastComponent(own);
    const named = own.len > 0 and !relative.isRelative(own[last..]) and (j.root == null or isBelow(place.canonical.?, j.root.?, own));
    if (named) return try j.gpa.dupe(u8, own[0..last -| 1]);
    return try std.mem.concat(j.gpa, u8, &.{ own, if (own.len > 0) "/" else "", ".." });
}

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

/// The directory `tree` is below in `canonical`, or `canonical` where it does not end in it.
fn topOf(canonical: []const u8, tree: []const u8) []const u8 {
    if (tree.len == 0 or canonical.len < tree.len + 1) return canonical;
    const top = canonical[0 .. canonical.len - tree.len - 1];
    return if (isBelow(canonical, top, tree)) top else canonical;
}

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

/// The separator of a matcher's paths.
pub fn separatorOf(m: Matcher) ?u8 {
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
fn baseOf(m: Matcher) []const u8 {
    return switch (m) {
        .pattern => |p| if (p.reading.fold or p.reading.nfc) relativeLead(p.base()) else p.base(),
        .set, .everything => "",
    };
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

/// Reads the paths that hold a `.` or `..` the matcher writes.
fn readerOf(gpa: Allocator, m: Matcher) Allocator.Error!relative.Reader {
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

test topOf {
    try std.testing.expectEqualStrings("/home/r", topOf("/home/r/a/b", "a/b"));
    try std.testing.expectEqualStrings("", topOf("/a", "a"));
    try std.testing.expectEqualStrings("/home/r", topOf("/home/r", ""));
    try std.testing.expectEqualStrings("/home/r/a", topOf("/home/r/a", "b"));
    try std.testing.expectEqualStrings("a", topOf("a", "a"));
}
