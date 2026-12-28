//! Owned expansion results. Paths stay valid until deinit.
const Paths = @This();
const std = @import("std");
const Entry = @import("options.zig").Entry;
const Allocator = std.mem.Allocator;

/// Private: each entry's path is an allocation from gpa.
gpa: Allocator,
entries: std.ArrayList(Entry) = .empty,

/// Releases all paths and the list.
pub fn deinit(p: *Paths) void {
    for (p.entries.items) |entry| p.gpa.free(entry.path);
    p.entries.deinit(p.gpa);
    p.* = undefined;
}

/// All matches, borrowed until deinit.
pub fn items(p: *const Paths) []const Entry {
    return p.entries.items;
}

/// Private: keeps a copy of what a walk returned.
pub fn add(p: *Paths, entry: Entry) Allocator.Error!void {
    var kept = entry;
    kept.path = try p.gpa.dupe(u8, entry.path);
    errdefer p.gpa.free(kept.path);
    try p.entries.append(p.gpa, kept);
}

/// Private: puts the entries in `Order.lexical`.
pub fn sort(p: *Paths, contents_first: bool) void {
    std.mem.sortUnstable(Entry, p.entries.items, contents_first, less);
}

fn less(contents_first: bool, a: Entry, b: Entry) bool {
    if (!contents_first) return std.mem.lessThan(u8, a.path, b.path);
    const shared = @min(a.path.len, b.path.len);
    for (a.path[0..shared], b.path[0..shared]) |x, y| if (x != y) return x < y;
    // One path is the start of the other: what follows it decides.
    for (shared..shared + 2) |at| {
        const x = unit(a, at);
        const y = unit(b, at);
        if (x != y) return x < y;
    }
    return false;
}

/// The byte at `at`, plus one, of a path in which a directory is followed by
/// a `/` and then by something past every byte: the end of what is below it.
/// Zero past the end.
fn unit(entry: Entry, at: usize) u16 {
    const path = entry.path;
    if (at < path.len) return @as(u16, path[at]) + 1;
    if (entry.kind != .dir) return 0;
    return if (at == path.len) @as(u16, '/') + 1 else if (at == path.len + 1) 257 else 0;
}
