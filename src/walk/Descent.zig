//! A walk of what is below one directory, depth first: the directories it
//! stands in, one open handle each, the innermost being read. A judge decides;
//! the same one is given to every call.
const Descent = @This();
const std = @import("std");
const aegis = @import("aegis");
const ignore = @import("../ignore.zig");
const options = @import("options.zig");
const Judge = @import("Judge.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Entry = options.Entry;

/// The directories open, outermost first. Each lives in `pool`, so it stays
/// where it is while the stack grows: its handle has one owner, at one
/// address.
frames: std.ArrayList(*Frame) = .empty,
pool: std.heap.MemoryPool(Frame) = .empty,
/// A match whose directory failed, returned by the call after the failure's.
owed: ?Entry = null,

const Frame = struct {
    dir: aegis.own.Dir,
    place: Judge.Place,
    reading: Judge.Reading,
    /// Where the ignore stack stood below this directory's files, where one
    /// is asked.
    mark: ?ignore.Mark,
    /// The directory itself, returned once what is below it was.
    after: ?Entry = null,
};

/// Closes every directory. What they were still to return is not returned.
pub fn clear(d: *Descent, io: Io, j: *Judge) void {
    while (d.frames.items.len > 0) _ = d.pop(io, j);
    d.owed = null;
}

pub fn deinit(d: *Descent, io: Io, j: *Judge) void {
    d.clear(io, j);
    d.frames.deinit(j.gpa);
    d.pool.deinit(j.gpa);
    d.* = undefined;
}

/// The next entry, or null once everything below was returned. Its path is `j`'s.
pub fn next(d: *Descent, io: Io, j: *Judge) options.NextError!?Entry {
    if (d.owed) |entry| {
        d.owed = null;
        return entry;
    }
    while (d.frames.items.len > 0) {
        const frame = d.innermost();
        const found = (try j.next(io, &frame.reading)) orelse {
            if (d.pop(io, j)) |entry| return entry;
            continue;
        };
        if (try d.take(io, j, frame.dir.borrow().*, &frame.place, found)) |entry| return entry;
    }
    return null;
}

/// Goes into what was `found` in `dir`, which stands at `place`, where it is entered. Returns it where
/// it comes before what is below it.
pub fn take(d: *Descent, io: Io, j: *Judge, dir: Io.Dir, place: *const Judge.Place, found: Judge.Found) options.NextError!?Entry {
    const entered = found.entered and (d.enter(io, j, dir, place, found.entry.name()) catch |err| {
        if (found.returned) d.owed = found.entry;
        return err;
    });
    if (!found.returned) return null;
    if (!entered or !j.options.contents_first) return found.entry;
    d.innermost().after = found.entry;
    return null;
}

fn innermost(d: *const Descent) *Frame {
    return d.frames.items[d.frames.items.len - 1];
}

/// Goes into `name` of `dir`. False where it is not to be walked.
fn enter(d: *Descent, io: Io, j: *Judge, dir: Io.Dir, place: *const Judge.Place, name: []const u8) options.OpenError!bool {
    var entered = (try j.descend(io, dir, place, name)) orelse return false;
    try d.push(io, j, &entered);
    return true;
}

/// Takes an entered directory, whether or not it can be kept.
pub fn push(d: *Descent, io: Io, j: *Judge, entered: *Judge.Entered) Allocator.Error!void {
    const frame = d.newFrame(j.gpa) catch |err| {
        j.leave(io, entered);
        return err;
    };
    frame.* = .{ .dir = entered.dir.move(), .place = entered.place, .reading = undefined, .mark = entered.mark };
    frame.reading = .init(frame.dir.borrow().*, &frame.place);
    d.frames.appendAssumeCapacity(frame);
}

fn newFrame(d: *Descent, gpa: Allocator) Allocator.Error!*Frame {
    try d.frames.ensureUnusedCapacity(gpa, 1);
    return d.pool.create(gpa);
}

/// Leaves the innermost directory: drops its ignore levels and closes it.
/// Returns the directory itself where it was to come after what is below it.
fn pop(d: *Descent, io: Io, j: *Judge) ?Entry {
    const frame = d.frames.pop().?;
    defer d.pool.destroy(frame);
    if (frame.mark) |mark| j.rules.?.popTo(mark);
    j.path.shrinkRetainingCapacity(frame.place.prefix);
    frame.reading.deinit(j.gpa);
    frame.dir.deinit(io);
    frame.place.deinit(j.gpa);
    var entry = frame.after orelse return null;
    // The names below it may have moved the path.
    entry.path = j.path.items;
    return entry;
}
