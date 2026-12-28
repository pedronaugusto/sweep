//! The names of one open directory, as the file system lists them or in the
//! caller's order.
const Listing = @This();
const std = @import("std");
const options = @import("options.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

iterator: Io.Dir.Iterator,
state: enum {
    /// Names are still to be read from the directory.
    reading,
    /// All were read and stand in `held`, sorted.
    sorted,
    over,
} = .reading,
/// The names' bytes, one after another.
text: std.ArrayList(u8) = .empty,
held: std.ArrayList(Held) = .empty,
index: usize = 0,

const Held = struct { start: usize, len: usize, kind: Io.File.Kind };

/// The names of `dir`, which was opened to be iterated and stays open while
/// they are read.
pub fn init(dir: Io.Dir) Listing {
    return .{ .iterator = dir.iterate() };
}

pub fn deinit(l: *Listing, gpa: Allocator) void {
    l.text.deinit(gpa);
    l.held.deinit(gpa);
    l.* = undefined;
}

/// The next name, borrowed until the next call. After an error the names read before it
/// are still given, then the listing ends; a cancel ends nothing.
pub fn next(l: *Listing, gpa: Allocator, io: Io, order: options.Order) (Allocator.Error || Io.Dir.Iterator.Error)!?options.Sibling {
    if (l.state == .reading) switch (order) {
        .filesystem, .lexical => {
            const item = l.iterator.next(io) catch |err| {
                if (err != error.Canceled) l.state = .over;
                return err;
            };
            if (item) |found| return .{ .name = found.name, .kind = found.kind };
            l.state = .over;
        },
        .siblings => |before| try l.sort(gpa, io, before),
    };
    if (l.state == .over) return null;
    if (l.index == l.held.items.len) {
        l.state = .over;
        return null;
    }
    const held = l.held.items[l.index];
    l.index += 1;
    return .{ .name = l.text.items[held.start..][0..held.len], .kind = held.kind };
}

/// Reads what is left of the directory and sorts it.
fn sort(l: *Listing, gpa: Allocator, io: Io, before: *const fn (options.Sibling, options.Sibling) bool) (Allocator.Error || Io.Dir.Iterator.Error)!void {
    const failure: ?Io.Dir.Iterator.Error = while (true) {
        // Before the name is taken, so that none is lost when there is no
        // memory for it.
        try l.held.ensureUnusedCapacity(gpa, 1);
        try l.text.ensureUnusedCapacity(gpa, Io.Dir.max_name_bytes);
        const item = (l.iterator.next(io) catch |err| {
            if (err == error.Canceled) return err;
            break err;
        }) orelse break null;
        const start = l.text.items.len;
        // Room is there but for a name longer than file systems have.
        try l.text.appendSlice(gpa, item.name);
        l.held.appendAssumeCapacity(.{ .start = start, .len = item.name.len, .kind = item.kind });
    };
    const Names = struct {
        text: []const u8,
        before: *const fn (options.Sibling, options.Sibling) bool,
        fn less(names: @This(), a: Held, b: Held) bool {
            return names.before(names.at(a), names.at(b));
        }
        fn at(names: @This(), held: Held) options.Sibling {
            return .{ .name = names.text[held.start..][0..held.len], .kind = held.kind };
        }
    };
    // Stable, so names the caller holds equal stay as they were listed.
    std.mem.sort(Held, l.held.items, Names{ .text = l.text.items, .before = before }, Names.less);
    l.state = .sorted;
    if (failure) |err| return err;
}
