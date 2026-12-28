//! The entries of a walk in `Order.lexical`: all of them, then one by one.
const Collected = @This();
const std = @import("std");
const options = @import("options.zig");
const Paths = @import("Paths.zig");
const Io = std.Io;

/// The matches read so far, sorted once `complete`.
paths: Paths,
/// Whether every match is in `paths`.
complete: bool = false,
/// The next of `paths`.
index: usize = 0,

pub fn deinit(c: *Collected) void {
    c.paths.deinit();
    c.* = undefined;
}

/// The next entry, once `walk.nextRaw(io)` has given its last. After an error what
/// was read is kept, and the next call goes on.
pub fn next(c: *Collected, io: Io, walk: anytype, contents_first: bool) options.NextError!?options.Entry {
    if (!c.complete) {
        while (try walk.nextRaw(io)) |entry| try c.paths.add(entry);
        c.paths.sort(contents_first);
        c.complete = true;
    }
    const entries = c.paths.items();
    if (c.index == entries.len) return null;
    const entry = entries[c.index];
    c.index += 1;
    return entry;
}
