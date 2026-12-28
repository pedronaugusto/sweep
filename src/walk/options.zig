//! What a walk is asked and what it answers: the matcher, the options, the
//! guide that decides on the way, the entries and the failures.
const std = @import("std");
const glob = @import("../glob.zig");
const ignore = @import("../ignore.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A borrowed matcher. A set's cache must be dedicated to this walk.
pub const Matcher = union(enum) {
    pattern: *const glob.Pattern,
    set: struct { set: *const glob.Set, cache: *glob.Set.Cache },
    /// Every path: a walk that only an ignore stack narrows.
    everything,
};

/// Expansion policy, independent of the pattern dialect.
pub const Options = struct {
    /// Follow directory symlinks; cycles through an ancestor are skipped.
    follow_symlinks: bool = false,
    /// Include hidden entries when the pattern permits them. False
    /// excludes hidden entries even if the pattern names them explicitly.
    hidden: bool = true,
    /// With `hidden` false, take what Windows marks hidden for hidden too, and
    /// not only a name that starts with a dot. Costs a query for each entry
    /// that would be returned or entered there, and does nothing elsewhere.
    hidden_attribute: bool = false,
    /// Return files alone rather than both files and directories.
    files_only: bool = false,
    /// The order entries come in.
    order: Order = .filesystem,
    /// Return a directory after everything below it, its handle closed,
    /// rather than before: to remove a tree, or to sum it up.
    contents_first: bool = false,
    /// Which depths are returned. A directory above the least is still
    /// entered, and one at the greatest is not.
    depth: Depth = .{},
    /// Enter no directory on another file system than the one the walk was
    /// given: a mount point is returned and not entered. Needs directory
    /// handles of the system's own, which a simulated `std.Io` has not.
    same_file_system: bool = false,
    /// Decides which directories are entered and which failures end a call.
    guide: ?Guide = null,
    /// Ignore files, stacked as the walk goes: each directory's
    /// (`ignore.Options.file_names`) are read through the handle the
    /// walk holds as it enters, and dropped as it leaves, and an
    /// excluded entry is neither returned nor entered. The stack holds
    /// the caller's levels below them; it is borrowed, and asked by this
    /// walk alone while it runs.
    ignore: ?*ignore.Stack = null,
};

/// The depths a walk returns, counted as `Entry.depth` is: 1 is a name in the
/// directory given.
pub const Depth = struct {
    least: usize = 0,
    greatest: usize = std.math.maxInt(usize),
};

/// The order a walk returns entries in.
pub const Order = union(enum) {
    /// As the file system lists them.
    filesystem,
    /// By path, over the whole walk: collects every match before returning
    /// the first one. With `Options.contents_first` a directory stands where
    /// what is below it ends.
    lexical,
    /// Each directory's names sorted by this function, which says whether `a`
    /// comes before `b`, and returned as the walk goes. Holds the names of the
    /// directories the walk stands in, and no others.
    siblings: *const fn (a: Sibling, b: Sibling) bool,

    /// Each directory's names in the order of their bytes.
    pub const by_name: Order = .{ .siblings = nameBefore };

    fn nameBefore(a: Sibling, b: Sibling) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// One of the names of a directory, to be ordered among them.
pub const Sibling = struct {
    /// Borrowed for the call.
    name: []const u8,
    /// As the directory lists it: a link is a link, followed or not, and a
    /// file system that does not say gives `.unknown`.
    kind: Io.File.Kind,
};

/// What a walk found.
pub const Entry = struct {
    /// Relative to the directory given, `/` between names on every platform.
    /// Borrowed until the next call or deinit; in a guide, for the call.
    path: []const u8,
    /// What patterns and ignore rules take it for: a directory or not.
    kind: glob.Kind,
    /// What the file system says it is: a regular file, a link, a socket, a
    /// device. Where links are followed, what the link leads to. `.unknown`
    /// for what the system has no name for.
    file_kind: Io.File.Kind,
    /// Its name is a symbolic link, whether followed or not.
    link: bool,
    /// How many names `path` holds: 1 for one in the directory given.
    depth: usize,

    /// The last name of the path.
    pub fn name(entry: Entry) []const u8 {
        return if (std.mem.findScalarLast(u8, entry.path, '/')) |slash| entry.path[slash + 1 ..] else entry.path;
    }
};

/// Something a walk could not do.
pub const Failure = struct {
    /// The path it happened at, as an entry's; empty for the directory given.
    /// Borrowed for the call.
    path: []const u8,
    err: NextError,
    action: Action,

    pub const Action = enum {
        /// Asking what the name is: it is passed over.
        look,
        /// Opening the directory: it is not entered.
        open,
        /// Listing the directory: what was listed before stands.
        read,
        /// Reading an ignore file of the directory, which is then not
        /// entered: its entries would be decided without a rule.
        ignore_files,
    };
};

/// What to do about a failure.
pub const OnFailure = enum {
    /// The call returns the error. The next one goes on.
    fail,
    /// The walk goes on as if it had been told nothing.
    skip,
};

/// The caller's decisions during a walk, by a pointer and a table of functions
/// as `std.mem.Allocator` has one. Made with `of`. A `Parallel` walk calls it from
/// several tasks at once.
pub const Guide = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Whether the walk goes into `directory`. Asked once for each directory it
        /// would enter, before opening it, whether or not the directory itself
        /// matches; the answer changes nothing about returning it. Null enters
        /// every one.
        enter: ?*const fn (context: *anyopaque, directory: Entry) bool,
        /// Told each failure as it happens. Null fails.
        failed: ?*const fn (context: *anyopaque, failure: Failure) OnFailure,
    };

    /// The functions of a guide whose state is a `T`.
    pub fn Calls(comptime T: type) type {
        return struct {
            /// `VTable.enter`.
            enter: ?fn (guide: *T, directory: Entry) bool = null,
            /// `VTable.failed`.
            failed: ?fn (guide: *T, failure: Failure) OnFailure = null,
        };
    }

    /// A guide that calls these functions with `context`, which must outlive the walk.
    pub fn of(comptime T: type, context: *T, comptime calls: Calls(T)) Guide {
        const erased = struct {
            fn enter(pointer: *anyopaque, directory: Entry) bool {
                const guide: *T = @ptrCast(@alignCast(pointer)); // safe: `of` stores a `*T` beside this table
                return calls.enter.?(guide, directory);
            }
            fn failed(pointer: *anyopaque, failure: Failure) OnFailure {
                const guide: *T = @ptrCast(@alignCast(pointer)); // safe: `of` stores a `*T` beside this table
                return calls.failed.?(guide, failure);
            }
            const vtable: VTable = .{
                .enter = if (calls.enter == null) null else &enter,
                .failed = if (calls.failed == null) null else &failed,
            };
        };
        return .{ .context = context, .vtable = &erased.vtable };
    }
};

/// Opening, reading or allocating the expansion failed.
pub const OpenError = Allocator.Error || Io.Dir.OpenError || Io.Dir.RealPathError || ignore.FileError || error{InvalidSeparator};
/// Traversal failed; the walk remains valid and still needs deinit.
/// Asked again it goes on past what it failed at, and in either
/// order returns every match it had read.
pub const NextError = OpenError || Io.Dir.Iterator.Error || Io.Dir.StatFileError;
