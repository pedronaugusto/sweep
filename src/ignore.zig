//! Ignore files stacked as git stacks them (`dir.c`). Each file is a level:
//! its lines one `Set`, the last matching line deciding within it. Levels
//! fall in three groups, ranked lowest first: files (`core.excludesFile`,
//! then `info/exclude`), the per-directory files, and patterns from a
//! command line. Within a group the level added later wins, so a deeper
//! directory overrides a shallower one. A path under an excluded directory
//! stays excluded whatever a deeper line says; a directory excluded only by
//! its contents (`dir/*`) is not excluded, and is entered.
const std = @import("std");
const aegis = @import("aegis");
const input = @import("input.zig");
const set_mod = @import("set.zig");
const syntax = @import("syntax.zig");
const gitignore = @import("gitignore.zig");
const repository = @import("repository.zig");
const program = @import("program.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Set = set_mod.Set;
const Kind = set_mod.Kind;

/// Where a level's patterns rank: a level of a higher group wins over any
/// of a lower one, whatever their order.
pub const Group = enum {
    /// `core.excludesFile` and `info/exclude`, git's `EXC_FILE`.
    file,
    /// A directory's ignore files, git's `EXC_DIRS`.
    directory,
    /// Patterns a caller names (`--exclude`, `clean -e`), git's `EXC_CMDL`.
    command_line,
};

/// The line that decided, as `git check-ignore -v` names it.
pub const Origin = struct {
    /// The level's source, as the caller named it. Borrowed from the stack.
    source: []const u8,
    /// One-based: the line in its file, or the pattern's place among those
    /// given.
    line: u32,
    /// The line as `git check-ignore -v` names it: without its line feed or
    /// CR, and without the trailing spaces git trims. Borrowed from the stack.
    text: []const u8,
    /// A `!` line: its match re-includes.
    negated: bool,
};

/// Whether a path is excluded, and which line said so.
pub const Match = struct {
    /// `false` with an origin: a negation re-included the path. `false`
    /// with none: no line matched. `true` with none: the path is or is below
    /// a `.git`, in a stack of `Stack.initRepository`.
    excluded: bool,
    by: ?Origin,
};

/// Whether a file's own name may be a symbolic link.
pub const Links = input.Links;

/// What a file that is there but cannot be read does.
pub const Unreadable = enum {
    /// The call fails with the error; nothing was added.
    fail,
    /// The file counts as absent and is listed in `Stack.skipped`, as git
    /// warns and goes on.
    skip,
};

/// Reading a file failed.
pub const ReadError = input.ReadError;

/// A pattern could not join a level.
pub const AddError = Allocator.Error || error{
    /// The lines together are more than one automaton counts, 2^28 nodes at
    /// two a byte at most: no file within `Options.max_file`'s default is.
    /// git would match them, so the level is not added without them.
    PatternTooLong,
};

/// Adding a file's level failed.
pub const FileError = ReadError || AddError;

/// What git would take from the user's environment and a caller of
/// `Stack.initRepository` hands in.
pub const User = repository.User;

/// Finding a repository and its ignore files failed.
pub const RepositoryError = repository.Error || Io.Dir.OpenError || FileError;

/// A file read as absent under `Unreadable.skip`, and why.
pub const Skipped = struct {
    /// Borrowed from the stack.
    source: []const u8,
    reason: FileError,
};

/// Where a level's patterns belong.
pub const Place = struct {
    group: Group,
    /// The directory the patterns are relative to, `/`-separated, without
    /// a trailing slash; empty at the root. Copied.
    base: []const u8 = "",
    /// What `Origin.source` says. Copied.
    source: []const u8,
};

/// How a stack reads and matches.
pub const Options = struct {
    /// `.ascii_git` for `core.ignoreCase`.
    case: syntax.Case = .sensitive,
    /// The names of a directory's ignore files, read in order: a later
    /// name's lines win over an earlier one's in the same directory.
    file_names: []const []const u8 = &.{".gitignore"},
    /// The most bytes one file may hold: git's `PATTERN_MAX_FILE_SIZE`.
    max_file: aegis.units.Bytes(u64) = .fromRaw(100 << 20),
    unreadable: Unreadable = .fail,
    /// Each level's cache capacity.
    cache: Set.Bytes = .fromRaw(1 << 16),
};

/// A position in a stack, to pop back to.
pub const Mark = enum(usize) { _ };

/// The levels of ignore files, in the order added. A stack and its caches
/// are asked from one thread at a time.
pub const Stack = struct {
    /// Private: what every level and list comes from.
    gpa: Allocator,
    /// Private: as given at `init`.
    options: Options,
    /// Private: the levels, in the order added.
    levels: std.ArrayList(Level) = .empty,
    /// Private: the last level added at the root; `Level.before` leads to
    /// the others there.
    root: ?usize = null,
    /// Private: the last level added at each other base. The bases are in
    /// the order they came, and a key borrows from its base's first level,
    /// so the last key goes as that level is dropped.
    bases: std.array_hash_map.String(usize) = .empty,
    /// Private: whether the levels being added are a walk's, which asks
    /// `match` alone while they stand.
    walked: bool = false,
    /// Private: where the directory a walk or a `Checker` is given lies below
    /// the one the stack's paths are relative to; empty where they are one. Owned.
    tree: []u8 = &.{},
    /// Private: whether the paths are a repository's, whose `.git` is no part
    /// of the work tree.
    repository: bool = false,
    /// Private: files read as absent under `Unreadable.skip`.
    skips: std.ArrayList(Skipped) = .empty,

    const Level = struct {
        group: Group,
        /// Owned.
        base: []u8,
        /// Owned.
        source: []u8,
        /// Owned: the file's bytes or the patterns' copies, which each
        /// origin's text borrows.
        text: []u8,
        /// Owned: one per set entry.
        origins: []Origin,
        set: Set,
        cache: Set.Cache,
        /// The set was built to be asked whole paths alone.
        walked: bool,
        /// All but the cache is another stack's.
        borrowed: bool = false,
        /// The level added before this one at the same base.
        before: ?usize,
        /// Where a `matchPath` pass stands; null when each prefix is asked
        /// as a path of its own.
        walking: ?Set.Ancestors = null,
        /// The next level that pass asks.
        next: ?usize = null,

        fn deinit(level: *Level, gpa: Allocator) void {
            level.cache.deinit();
            if (level.borrowed) {
                level.* = undefined;
                return;
            }
            level.set.deinit();
            gpa.free(level.origins);
            gpa.free(level.text);
            gpa.free(level.source);
            gpa.free(level.base);
            level.* = undefined;
        }

        /// Whether the level's lines decide about `rest`, a path as its
        /// base spells it. A directory's file decides for what is below the
        /// directory, so for no path that leaves it by a `..`; the other
        /// groups' lines hold wherever the path leads.
        fn decides(level: *const Level, rest: []const u8) bool {
            return level.group != .directory or !leaves(rest);
        }

        /// The last line that matches `path`, the next directory of a
        /// `matchPath` pass or its whole path.
        fn step(level: *Level, path: []const u8, kind: Kind) ?Set.Index {
            if (level.walking) |*walking| return (walking.next() orelse return null).last;
            return level.set.last(&level.cache, below(level.base, path) orelse return null, kind);
        }
    };

    /// An empty stack, which excludes nothing.
    pub fn init(gpa: Allocator, options: Options) Stack {
        return .{ .gpa = gpa, .options = options };
    }

    /// The stack git asks for a directory: the rules of the repository `dir`
    /// is in, for a `Walk.Options.ignore` or a `Checker` over `dir`. Null where
    /// it is in none.
    ///
    /// The levels are gitignore(5)'s, lowest first: the file `core.excludesFile`
    /// names, else `git/ignore` of the user's configuration home; the
    /// repository's `info/exclude`; the ignore files of each directory from the
    /// top of the work tree down to the one above `dir`, whose own the walk reads. As in git, `.git` is excluded, `core.ignoreCase`
    /// folds case (`Options.case` holds where it is not set), and nothing is read
    /// inside an excluded directory. Every path the stack is asked about itself,
    /// `Origin.source` and `Place.base` are relative to the top of the work tree.
    ///
    /// `core.excludesFile` is what the configuration files say, read in
    /// git-config(1)'s order: `User.system_config`, the user's two, the
    /// repository's `config` and its `config.worktree` where
    /// `extensions.worktreeConfig` is set, with the files `include.path` names.
    /// Not followed are `includeIf`, `core.worktree`, and the `GIT_` variables.
    /// Each file read may hold `Options.max_file` bytes. A caller adds a command
    /// line's patterns after it.
    ///
    /// Needs `Io.Dir.realPath` for `dir`, to know its name in the tree
    /// (`error.OperationUnsupported` where the system cannot tell).
    pub fn initRepository(gpa: Allocator, io: Io, dir: Io.Dir, user: User, options: Options) RepositoryError!?Stack {
        var found = (try repository.find(gpa, io, dir, user, options.max_file)) orelse return null;
        defer found.deinit();
        var s: Stack = .init(gpa, options);
        errdefer s.deinit();
        if (found.ignore_case) s.options.case = .ascii_git;
        s.repository = true;
        s.tree = try gpa.dupe(u8, found.tree);
        for ([_]?[]const u8{ found.excludes_file, found.exclude }) |named| {
            const source = named orelse continue;
            const path = try found.at(source);
            defer gpa.free(path);
            try s.addFile(io, dir, path, .{ .group = .file, .source = source }, .follow);
        }
        // The top is as many `../` away as `tree` has names; each name below
        // it is one less.
        var up = found.top;
        var base: usize = 0;
        while (up.len > 0) {
            if (base > 0 and s.matchPath(s.tree[0..base], .dir).excluded) break;
            const above = try dir.openDir(io, up, .{});
            defer above.close(io);
            try s.addDirectory(io, above, s.tree[0..base]);
            up = up["../".len..];
            base = std.mem.findScalarPos(u8, s.tree, if (base == 0) 0 else base + 1, '/') orelse s.tree.len;
        }
        return s;
    }

    /// Frees every level.
    pub fn deinit(s: *Stack) void {
        s.popTo(@fromBackingInt(@intCast(0)));
        s.levels.deinit(s.gpa);
        s.bases.deinit(s.gpa);
        for (s.skips.items) |entry| s.gpa.free(entry.source);
        s.skips.deinit(s.gpa);
        s.gpa.free(s.tree);
        s.* = undefined;
    }

    /// Where the stack stands, for `popTo`.
    pub fn mark(s: *const Stack) Mark {
        return @fromBackingInt(@intCast(s.levels.items.len));
    }

    /// Drops every level added since `at`: a walk leaving a directory.
    pub fn popTo(s: *Stack, at: Mark) void {
        while (s.levels.items.len > @backingInt(at)) {
            var level = s.levels.pop().?;
            if (level.base.len == 0) {
                s.root = level.before;
            } else if (level.before) |before| {
                s.bases.getPtr(level.base).?.* = before;
            } else _ = s.bases.pop();
            level.deinit(s.gpa);
        }
    }

    /// The files read as absent under `Unreadable.skip`, oldest first.
    pub fn skipped(s: *const Stack) []const Skipped {
        return s.skips.items;
    }

    /// A level from an ignore file's text, by its line grammar
    /// (`gitignore.parseLine`), a leading UTF-8 byte order mark passed over.
    /// The text is copied.
    pub fn addText(s: *Stack, text: []const u8, place: Place) AddError!void {
        try s.addLevel(try s.gpa.dupe(u8, text), .lines, place);
    }

    /// A level of patterns as given, with none of a file's line grammar
    /// (`gitignore.parsePattern`, git's `add_pattern` for `clean -e`).
    /// Copied.
    pub fn addPatterns(s: *Stack, patterns: []const []const u8, place: Place) AddError!void {
        const owned = try std.mem.concat(s.gpa, u8, patterns);
        const pieces = s.gpa.alloc([]const u8, patterns.len) catch |err| {
            s.gpa.free(owned);
            return err;
        };
        defer s.gpa.free(pieces);
        var at: usize = 0;
        for (patterns, pieces) |pattern, *piece| {
            piece.* = owned[at..][0..pattern.len];
            at += pattern.len;
        }
        try s.addLevel(owned, .{ .patterns = pieces }, place);
    }

    /// A level from the file at `path` in `dir`; nothing when it is absent.
    /// A file that cannot be read fails or is skipped as `Options.unreadable`
    /// says.
    pub fn addFile(s: *Stack, io: Io, dir: Io.Dir, path: []const u8, place: Place, links: Links) FileError!void {
        const text = s.read(io, dir, path, links) catch |err| return s.unreadable(place.source, err);
        const owned = text orelse return;
        // `addLevel` takes the text whatever it returns, a failure included.
        s.addLevel(owned, .lines, place) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PatternTooLong => return s.unreadable(place.source, error.PatternTooLong),
        };
    }

    /// A directory's ignore files (`Options.file_names`), each a level of
    /// group `directory` relative to `base`. `dir` is that directory; a
    /// file there is read only as a file, never through a link. On an error
    /// nothing was added, of the files read before it either.
    pub fn addDirectory(s: *Stack, io: Io, dir: Io.Dir, base: []const u8) FileError!void {
        const levels = s.mark();
        const skips = s.skips.items.len;
        errdefer {
            s.popTo(levels);
            while (s.skips.items.len > skips) s.gpa.free(s.skips.pop().?.source);
        }
        for (s.options.file_names) |name| {
            const source = try joined(s.gpa, base, name);
            defer s.gpa.free(source);
            try s.addFile(io, dir, name, .{ .group = .directory, .base = base, .source = source }, .refuse);
        }
    }

    /// Private: `addDirectory` for a walk, which asks each path by itself and
    /// drops the levels as it leaves.
    pub fn addWalked(s: *Stack, io: Io, dir: Io.Dir, base: []const u8) FileError!void {
        s.walked = true;
        defer s.walked = false;
        return s.addDirectory(io, dir, base);
    }

    /// Private: whether `tree` lies in an excluded directory, so that nothing
    /// in it is anything but excluded.
    pub fn excludesTree(s: *Stack) bool {
        return s.tree.len > 0 and s.matchPath(s.tree, .dir).excluded;
    }

    /// Private: a stack another task asks and reads files with as this one, from
    /// `gpa`. It holds no level.
    pub fn sibling(s: *const Stack, gpa: Allocator) Stack {
        var other: Stack = .init(gpa, s.options);
        other.repository = s.repository;
        return other;
    }

    /// Private: puts the levels of `from` on top of this stack's, with caches of their own: `from` may
    /// be asked by nobody meanwhile, lent to any number of tasks, and must outlive them here. On an error nothing was added.
    pub fn borrow(s: *Stack, from: *const Stack) Allocator.Error!void {
        const levels = s.mark();
        errdefer s.popTo(levels);
        for (from.levels.items) |*level| {
            try s.levels.ensureUnusedCapacity(s.gpa, 1);
            if (level.base.len > 0) try s.bases.ensureUnusedCapacity(s.gpa, 1);
            const cache: Set.Cache = try .init(s.gpa, &level.set, .{ .capacity = s.options.cache });
            s.levels.appendAssumeCapacity(.{
                .group = level.group,
                .base = level.base,
                .source = level.source,
                .text = level.text,
                .origins = level.origins,
                .set = level.set,
                .cache = cache,
                .walked = level.walked,
                .borrowed = true,
                .before = s.link(level.base, s.levels.items.len),
            });
        }
    }

    /// Private: whether it holds no level.
    pub fn isEmpty(s: *const Stack) bool {
        return s.levels.items.len == 0;
    }

    /// Private: lists here what `from` skipped.
    pub fn noteSkipped(s: *Stack, from: *const Stack) Allocator.Error!void {
        for (from.skips.items) |entry| try s.noteOne(entry.source, entry.reason);
    }

    fn unreadable(s: *Stack, source: []const u8, err: FileError) FileError!void {
        if (err == error.OutOfMemory or err == error.Canceled or s.options.unreadable == .fail) return err;
        try s.noteOne(source, err);
    }

    fn noteOne(s: *Stack, source: []const u8, reason: FileError) Allocator.Error!void {
        const copy = try s.gpa.dupe(u8, source);
        errdefer s.gpa.free(copy);
        try s.skips.append(s.gpa, .{ .source = copy, .reason = reason });
    }

    fn read(s: *Stack, io: Io, dir: Io.Dir, path: []const u8, links: Links) ReadError!?[]u8 {
        return input.file(io, dir, path, s.gpa, s.options.max_file, links);
    }

    /// How a level's text divides: a file's lines, or patterns given whole,
    /// each a slice of the text.
    const Pieces = union(enum) {
        lines,
        patterns: []const []const u8,

        /// The next piece; `at` counts those given, one-based after the
        /// call.
        fn next(p: Pieces, at: *usize, lines: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
            defer at.* += 1;
            return switch (p) {
                .lines => lines.next(),
                .patterns => |all| if (at.* < all.len) all[at.*] else null,
            };
        }
    };

    /// A piece of a level, read: its line, the pattern no longer than an
    /// automaton counts nodes, which bounds every count the compiler keeps
    /// of it.
    const Read = struct { line: gitignore.Line };

    /// Null for a piece that leaves no pattern.
    fn readPiece(pieces: Pieces, raw: []const u8) error{PatternTooLong}!?Read {
        const line = switch (pieces) {
            .lines => gitignore.parseLine(raw),
            .patterns => gitignore.parsePattern(raw),
        } orelse return null;
        if (line.pattern.len > program.Node.max_arg) return error.PatternTooLong;
        return .{ .line = line };
    }

    /// A file's text after the UTF-8 byte order mark it may begin with: git's
    /// `skip_utf8_bom`. One mark goes; any other is part of its line.
    fn afterMark(text: []const u8) []const u8 {
        return std.mem.cutPrefix(u8, text, "\xEF\xBB\xBF") orelse text;
    }

    /// Takes `text`, whatever it returns.
    fn addLevel(s: *Stack, text: []u8, pieces: Pieces, place: Place) AddError!void {
        var text_owned = true;
        defer if (text_owned) s.gpa.free(text);
        var origins: std.ArrayList(Origin) = .empty;
        defer origins.deinit(s.gpa);
        var builder: Set.Builder = .init(s.gpa);
        defer builder.deinit();
        var lines = std.mem.splitScalar(u8, afterMark(text), '\n');
        var at: usize = 0;
        var number: u32 = 0;
        while (pieces.next(&at, &lines)) |raw| {
            number = aegis.int.cast(u32, at) catch return error.PatternTooLong;
            const piece = try aegis.input.Untrusted([]const u8).init(raw).parse(pieces, readPiece) orelse continue;
            const line = piece.line;
            var entry = line.entry;
            entry.options.case = s.options.case;
            _ = builder.add(line.pattern, entry) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.PatternTooLong => return error.PatternTooLong,
                // git's wildmatch aborts on what sweep refuses, so the line
                // never matches there either: leaving it out decides alike.
                error.InvalidPattern => continue,
                // Every entry here takes git's slash.
                error.SeparatorMismatch => unreachable,
            };
            // As git names the line: without its CR and the spaces it trims.
            const written = if (pieces == .lines) gitignore.trimTrailingSpaces(if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw) else raw;
            try origins.append(s.gpa, .{ .source = "", .line = number, .text = written, .negated = line.negated });
        }
        if (origins.items.len == 0) return;

        try s.levels.ensureUnusedCapacity(s.gpa, 1);
        if (place.base.len > 0) try s.bases.ensureUnusedCapacity(s.gpa, 1);
        const base = try s.gpa.dupe(u8, place.base);
        errdefer s.gpa.free(base);
        const source = try s.gpa.dupe(u8, place.source);
        errdefer s.gpa.free(source);
        for (origins.items) |*origin| origin.source = source;
        const owned_origins = try origins.toOwnedSlice(s.gpa);
        errdefer s.gpa.free(owned_origins);
        const built = if (s.walked) set_mod.buildWhole(&builder) else builder.build();
        var compiled = built catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PatternTooLong => return error.PatternTooLong,
        };
        errdefer compiled.deinit();
        // The cache holds the set's parts, which stay where they are when
        // the set is moved into the level.
        var cache: Set.Cache = try .init(s.gpa, &compiled, .{ .capacity = s.options.cache });
        errdefer cache.deinit();
        s.levels.appendAssumeCapacity(.{
            .group = place.group,
            .base = base,
            .source = source,
            .text = text,
            .origins = owned_origins,
            .set = compiled,
            .cache = cache,
            .walked = s.walked,
            .before = s.link(base, s.levels.items.len),
        });
        text_owned = false;
    }

    /// Makes the level about to stand at `at` the last of its `base`, for
    /// which there is room, and returns the one that was.
    fn link(s: *Stack, base: []const u8, at: usize) ?usize {
        if (base.len == 0) {
            const before = s.root;
            s.root = at;
            return before;
        }
        const held = s.bases.getOrPutAssumeCapacity(base);
        const before = if (held.found_existing) held.value_ptr.* else null;
        held.value_ptr.* = at;
        return before;
    }

    /// Drops each level read from an ignore file of `dir` or below it, and
    /// what was skipped there. The first `levels` and `skips` stay, being the
    /// caller's, and so does a level of another group. Every `Mark` is void.
    fn drop(s: *Stack, dir: []const u8, levels: usize, skips: usize) void {
        // The keys are borrowed from the levels.
        s.bases.clearRetainingCapacity();
        s.root = null;
        var kept: usize = 0;
        for (s.levels.items, 0..) |*level, i| {
            if (i >= levels and level.group == .directory and atOrBelow(dir, level.base)) {
                level.deinit(s.gpa);
                continue;
            }
            if (kept != i) s.levels.items[kept] = level.*;
            const held = &s.levels.items[kept];
            held.before = s.link(held.base, kept);
            kept += 1;
        }
        s.levels.shrinkRetainingCapacity(kept);
        s.dropSkips(dir, skips);
    }

    /// Lets go of what was skipped at `dir` or below it, but for the first
    /// `given`.
    fn dropSkips(s: *Stack, dir: []const u8, given: usize) void {
        var kept = given;
        for (s.skips.items[given..]) |entry| {
            if (atOrBelow(dir, entry.source)) {
                s.gpa.free(entry.source);
                continue;
            }
            s.skips.items[kept] = entry;
            kept += 1;
        }
        s.skips.shrinkRetainingCapacity(kept);
    }

    /// Whether the last name of `path` is the repository's own, which `dir.c`
    /// passes over before it asks any rule.
    fn isGit(s: *const Stack, path: []const u8) bool {
        if (!s.repository) return false;
        const name = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        return if (s.options.case == .sensitive) std.mem.eql(u8, name, ".git") else std.ascii.eqlIgnoreCase(name, ".git");
    }

    /// Whether `path` is excluded, by the path alone: its parents are a
    /// walk's to have decided. `path` is `/`-separated and relative to the
    /// stack's root. Nothing in it is resolved: a level of group `directory`
    /// says nothing about a path that starts with a `..` below its base.
    pub fn match(s: *Stack, path: []const u8, kind: Kind) Match {
        if (s.isGit(path)) return .{ .excluded = true, .by = null };
        var best: ?Found = null;
        for (s.levels.items, 0..) |*level, i| {
            const relative = below(level.base, path) orelse continue;
            if (!level.decides(relative)) continue;
            const hit = level.set.last(&level.cache, relative, kind) orelse continue;
            best = Found.better(best, .{ .level = i, .group = level.group, .entry = hit.raw() });
        }
        return s.decision(best);
    }

    /// Whether `path` is excluded, its parents considered, each level above
    /// it read once over the path: an excluded parent decides, and a
    /// negation below it brings nothing back. `path` is as `match` takes it.
    pub fn matchPath(s: *Stack, path: []const u8, kind: Kind) Match {
        // The levels at and above the directory reached, linked by `next`.
        var asked = s.begin(null, s.root, path, kind);
        var at: usize = 0;
        while (true) {
            const slash = std.mem.findScalarPos(u8, path, at, '/');
            const end = slash orelse path.len;
            if (s.isGit(path[at..end])) return .{ .excluded = true, .by = null };
            var best: ?Found = null;
            var following = asked;
            while (following) |i| {
                const level = &s.levels.items[i];
                following = level.next;
                const hit = level.step(path[0..end], if (slash == null) kind else .dir) orelse continue;
                best = Found.better(best, .{ .level = i, .group = level.group, .entry = hit.raw() });
            }
            const decided = s.decision(best);
            if (decided.excluded or slash == null) return decided;
            at = end + 1;
            if (end > 0 and s.bases.count() > 0) asked = s.begin(asked, s.bases.get(path[0..end]), path[at..], kind);
        }
    }

    /// Starts a pass over `relative` on the levels of one base that decide
    /// about it, `last` the last of them, and returns them linked ahead of
    /// those already `asked`.
    fn begin(s: *Stack, asked: ?usize, last: ?usize, relative: []const u8, kind: Kind) ?usize {
        var head = asked;
        var added = last;
        while (added) |i| {
            const level = &s.levels.items[i];
            added = level.before;
            if (!level.decides(relative)) continue;
            level.walking = if (level.walked) null else level.set.ancestors(&level.cache, relative, kind);
            level.next = head;
            head = i;
        }
        return head;
    }

    const Found = struct {
        level: usize,
        group: Group,
        entry: u32,

        /// A higher group wins, and within a group the level added later,
        /// in whatever order they are offered.
        fn better(best: ?Found, next: Found) Found {
            const held = best orelse return next;
            if (next.group == held.group) return if (next.level > held.level) next else held;
            return if (@backingInt(next.group) > @backingInt(held.group)) next else held;
        }
    };

    fn decision(s: *const Stack, found: ?Found) Match {
        const f = found orelse return .{ .excluded = false, .by = null };
        const origin = s.levels.items[f.level].origins[f.entry];
        return .{ .excluded = !origin.negated, .by = origin };
    }
};

/// `path` below the directory `base`, or null when it is not below it.
fn below(base: []const u8, path: []const u8) ?[]const u8 {
    if (base.len == 0) return path;
    if (path.len <= base.len or path[base.len] != '/' or !std.mem.startsWith(u8, path, base)) return null;
    return path[base.len + 1 ..];
}

fn atOrBelow(dir: []const u8, path: []const u8) bool {
    return std.mem.eql(u8, dir, path) or below(dir, path) != null;
}

/// Whether `path` starts by leaving the directory it is relative to.
fn leaves(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "..") and (path.len == 2 or path[2] == '/');
}

fn joined(gpa: Allocator, base: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (base.len == 0) return gpa.dupe(u8, name);
    return std.mem.concat(gpa, u8, &.{ base, "/", name });
}

/// A stack asked one path at a time, outside a walk: a watcher deciding
/// what to register, a checkout meeting an untracked file. The ignore files
/// of every directory above a path are read the first time a path below it
/// is asked about, the shallowest first, so a deeper file still overrides a
/// shallower one; those inside an excluded directory are never read, as git
/// reads none, and neither is anything reached through a link, which the
/// tree holds as an entry. A directory counts as read only once its files
/// were read or found absent, so a question that failed, or was asked before
/// the directory was there, asks again. What was read stands until `forget`.
pub const Checker = struct {
    /// The levels: the caller's first (the `file` group, any command line),
    /// then each directory's as it is read. Owned.
    stack: Stack,
    /// The tree the paths are relative to: the caller's, which it closes.
    root: aegis.own.Unowned(Io.Dir),
    /// Private: the directories read, by their path in the stack. Keys owned.
    read: std.StringHashMapUnmanaged(void) = .empty,
    /// Private: how many directories were read directly below each that has
    /// any. Keys borrowed from `read`.
    under: std.StringHashMapUnmanaged(u32) = .empty,
    /// Private: how many of the stack's levels came with it.
    given_levels: usize = 0,
    /// Private: how many files the stack had skipped when it came.
    given_skips: usize = 0,
    /// Private: the path the stack is asked about, where it is not the caller's.
    asked: std.ArrayList(u8) = .empty,

    /// A checker over `stack`, which it now owns, for the tree at `root`.
    pub fn init(stack: Stack, root: Io.Dir) Checker {
        return .{ .stack = stack, .root = .of(root), .given_levels = stack.levels.items.len, .given_skips = stack.skips.items.len };
    }

    /// Frees the stack and what was read into it.
    pub fn deinit(c: *Checker) void {
        var stack = c.toStack();
        stack.deinit();
    }

    /// The stack, with every level read so far, handed back to its caller:
    /// the checker is finished, and needs no `deinit`.
    pub fn toStack(c: *Checker) Stack {
        c.under.deinit(c.stack.gpa);
        var keys = c.read.keyIterator();
        while (keys.next()) |key| c.stack.gpa.free(key.*);
        c.read.deinit(c.stack.gpa);
        c.asked.deinit(c.stack.gpa);
        const stack = c.stack;
        c.* = undefined;
        return stack;
    }

    /// Whether `path` is excluded, its parents considered
    /// (`Stack.matchPath`). `path` is `/`-separated and relative to `root`.
    pub fn match(c: *Checker, io: Io, path: []const u8, kind: Kind) FileError!Match {
        const asked = try c.inStack(path);
        try c.readAbove(io, asked);
        return c.stack.matchPath(asked, kind);
    }

    /// Lets go of what was read of the directory `path` and of every one below
    /// it, so that the next question about a path there reads their files
    /// again: for a caller that knows a directory was moved, removed or put in
    /// the place of another, or an ignore file in it changed. `path` is
    /// `/`-separated and relative to `root`, without a trailing slash; empty is
    /// the tree itself. The levels the stack came with stay. Nothing is read
    /// here, and every `Mark` of the stack is void after it.
    ///
    /// Costs a look-up where nothing was read of `path`. Where something was,
    /// it goes over the directories read if one is below `path`, and over the
    /// stack's levels if one of them is from there.
    pub fn forget(c: *Checker, path: []const u8) void {
        const gpa = c.stack.gpa;
        const dir = c.known(path) orelse return;
        const gone = c.read.fetchRemove(dir) orelse return;
        defer gpa.free(gone.key);
        if (c.parent(dir)) |above| {
            const count = c.under.getPtr(above).?;
            count.* -= 1;
            // One that stands here has something read below it.
            if (count.* == 0) _ = c.under.remove(above);
        }
        const deeper = c.under.remove(dir);
        if (deeper) {
            var keys = c.read.keyIterator();
            while (keys.next()) |held| {
                const key = held.*;
                if (below(dir, key) == null) continue;
                _ = c.under.remove(key);
                c.read.removeByPtr(held);
                gpa.free(key);
            }
        }
        const levels = if (dir.len == 0) c.stack.root != null else c.stack.bases.contains(dir);
        if (deeper or levels) {
            c.stack.drop(dir, c.given_levels, c.given_skips);
        } else c.stack.dropSkips(dir, c.given_skips);
    }

    /// The directory `path` as the stack knows it, or null where its name is
    /// longer than any the stack was asked about: nothing was read there.
    fn known(c: *Checker, path: []const u8) ?[]const u8 {
        const tree = c.stack.tree;
        if (tree.len == 0) return path;
        if (path.len == 0) return tree;
        // A directory is read for a path below it, whose name stood here.
        if (path.len >= c.asked.capacity -| tree.len) return null;
        c.asked.clearRetainingCapacity();
        c.asked.appendSliceAssumeCapacity(tree);
        c.asked.appendAssumeCapacity('/');
        c.asked.appendSliceAssumeCapacity(path);
        return c.asked.items;
    }

    /// The directory `dir` is in, or null for the tree itself.
    fn parent(c: *const Checker, dir: []const u8) ?[]const u8 {
        if (dir.len == c.stack.tree.len) return null;
        return dir[0 .. std.mem.findScalarLast(u8, dir, '/') orelse 0];
    }

    /// `path` as the stack knows it.
    fn inStack(c: *Checker, path: []const u8) Allocator.Error![]const u8 {
        const tree = c.stack.tree;
        if (tree.len == 0) return path;
        c.asked.clearRetainingCapacity();
        try c.asked.ensureUnusedCapacity(c.stack.gpa, tree.len);
        c.asked.appendSliceAssumeCapacity(tree);
        try c.asked.append(c.stack.gpa, '/');
        try c.asked.appendSlice(c.stack.gpa, path);
        return c.asked.items;
    }

    /// Reads the files of `root` and of each directory above `path`, which the stack
    /// knows by that name.
    fn readAbove(c: *Checker, io: Io, path: []const u8) FileError!void {
        const gpa = c.stack.gpa;
        const tree = c.stack.tree.len;
        var end = tree;
        while (true) {
            const dir = path[0..end];
            if (!c.read.contains(dir)) {
                // git reads nothing inside an excluded directory: all below
                // it is excluded by it.
                if (dir.len > 0 and c.stack.matchPath(dir, .dir).excluded) return;
                try c.read.ensureUnusedCapacity(gpa, 1);
                try c.under.ensureUnusedCapacity(gpa, 1);
                const key = try gpa.dupe(u8, dir);
                errdefer gpa.free(key);
                if (!try c.readDirectory(io, key)) {
                    // The tree holds nothing below here to read either.
                    gpa.free(key);
                    return;
                }
                c.read.putAssumeCapacity(key, {});
                if (c.parent(key)) |above| {
                    const count = c.under.getOrPutAssumeCapacity(c.read.getKey(above).?);
                    count.value_ptr.* = if (count.found_existing) count.value_ptr.* + 1 else 1;
                }
            }
            // The root's name ends before its `/`; without one the path starts there.
            const start = if (end == 0) 0 else end + 1;
            end = std.mem.findScalarPos(u8, path, start, '/') orelse return;
            // A path that starts with `/` is below no directory of the tree.
            if (end == @as(usize, if (tree == 0) 0 else tree + 1)) return;
        }
    }

    /// Reads the files of `dir`, a path of the stack, whose parents are
    /// directories of the tree. False where it is none itself.
    fn readDirectory(c: *Checker, io: Io, dir: []const u8) FileError!bool {
        const tree = c.stack.tree.len;
        if (dir.len == tree) {
            try c.stack.addDirectory(io, c.root.get(), dir);
            return true;
        }
        const path = if (tree == 0) dir else dir[tree + 1 ..];
        const found = input.directory(io, c.root.get(), path) catch |err| {
            try c.stack.unreadable(dir, err);
            return true;
        };
        const opened = found orelse return false;
        defer opened.close(io);
        try c.stack.addDirectory(io, opened, dir);
        return true;
    }
};

test {
    _ = input;
    _ = @import("gitconfig.zig");
    _ = @import("testing/ignore_test.zig");
    _ = @import("testing/repository_test.zig");
}
