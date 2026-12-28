//! The git repository a directory is in, and what decides beside the ignore
//! files of its work tree: `$GIT_DIR/info/exclude` and `core.excludesFile`.
//! Found as git 2.56.0's `setup.c` finds it, the environment left out; laid
//! out as gitrepository-layout(5) says.
const std = @import("std");
const aegis = @import("aegis");
const gitconfig = @import("gitconfig.zig");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// What git would take from the user's environment: a library reads none, so
/// the caller hands it in. All of it is borrowed for the call.
pub const User = struct {
    /// `$HOME`: where `.gitconfig` is, and what `~/` in a configuration means. Without it neither
    /// `.gitconfig` nor the files below `.config` are read.
    home: ?[]const u8 = null,
    /// `$XDG_CONFIG_HOME`, where it is set and not empty. Without it, `.config` in `home`.
    config_home: ?[]const u8 = null,
    /// The system's configuration, commonly `/etc/gitconfig`: git's own is
    /// where its build put it, which `git var GIT_CONFIG_SYSTEM` tells.
    system_config: ?[]const u8 = null,
    /// The global ignore file, where the caller knows it (`git config --type=path
    /// core.excludesFile`): what the configuration files say of it is not asked then. Empty for none.
    excludes_file: ?[]const u8 = null,
};

pub const Error = gitconfig.Error || Io.Dir.RealPathError || Io.Dir.StatFileError || error{
    /// A `.git` that is a file and names no repository.
    InvalidGitFile,
};

/// The most bytes read of a `.git` file and of `commondir`: git's own bound on the first.
const max_pointer = 1 << 20;

/// A repository, seen from the directory it was found from. Every path in it is absolute, or relative to `top`.
pub const Repository = struct {
    gpa: Allocator,
    /// The top of the work tree from the directory: a `../` for each name of `tree`.
    top: []u8,
    /// The directory's path below the top, `/`-separated; empty where it is the top.
    tree: []u8,
    /// The global ignore file, or null where there is none to read.
    excludes_file: ?[]u8,
    /// `info/exclude` of the common directory.
    exclude: []u8,
    /// `core.ignoreCase`.
    ignore_case: bool,

    pub fn deinit(r: *Repository) void {
        r.gpa.free(r.top);
        r.gpa.free(r.tree);
        if (r.excludes_file) |path| r.gpa.free(path);
        r.gpa.free(r.exclude);
        r.* = undefined;
    }

    /// `path`, one of the repository's, from the directory. Owned by the caller.
    pub fn at(r: *const Repository, path: []const u8) Allocator.Error![]u8 {
        return from(r.gpa, r.top, path);
    }
};

/// The repository `dir` is in, or null. No file read may hold more than `max` bytes.
pub fn find(gpa: Allocator, io: Io, dir: Io.Dir, user: User, max: aegis.units.Bytes(u64)) Error!?Repository {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical = buffer[0..try dir.realPath(io, &buffer)];
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(gpa);
    var above: []const u8 = canonical;
    var git = while (true) {
        if (try gitDirectory(gpa, io, dir, top.items)) |found| break found;
        above = Io.Dir.path.dirname(above) orelse return null;
        try top.appendSlice(gpa, "../");
    };
    defer git.deinit(gpa);
    const tree = try gpa.dupe(u8, std.mem.trimStart(u8, canonical[above.len..], if (Io.Dir.path.isSep('\\')) "/\\" else "/"));
    errdefer gpa.free(tree);
    for (tree) |*c| if (Io.Dir.path.isSep(c.*)) {
        c.* = '/';
    };

    var reader: gitconfig.Reader = .{ .gpa = gpa, .io = io, .dir = .of(dir), .max = max, .home = user.home };
    defer reader.deinit();
    if (user.system_config) |path| try reader.read(path, .fail);
    try readBelow(&reader, configHome(user), "/git/config");
    if (user.home) |home| try readBelow(&reader, .{ home, "" }, "/.gitconfig");
    reader.own = true;
    try readOwn(&reader, top.items, git.common, "/config");
    if (reader.settings.worktree_config) try readOwn(&reader, top.items, git.own, "/config.worktree");

    const excludes_file = try excludesFile(&reader, top.items, user);
    errdefer if (excludes_file) |path| gpa.free(path);
    const exclude = try std.mem.concat(gpa, u8, &.{ git.common, "/info/exclude" });
    errdefer gpa.free(exclude);
    return .{
        .gpa = gpa,
        .top = try top.toOwnedSlice(gpa),
        .tree = tree,
        .excludes_file = excludes_file,
        .exclude = exclude,
        .ignore_case = reader.settings.ignore_case,
    };
}

/// Git's directory for a work tree, both paths relative to its top or absolute. Owned.
const GitDirectory = struct {
    /// This work tree's own.
    own: []u8,
    /// What all work trees of the repository share: `own` but in a linked one.
    common: []u8,

    fn deinit(g: *GitDirectory, gpa: Allocator) void {
        gpa.free(g.own);
        gpa.free(g.common);
        g.* = undefined;
    }
};

/// Git's directory for a work tree whose top is `top` from `dir`, or null where that is none.
fn gitDirectory(gpa: Allocator, io: Io, dir: Io.Dir, top: []const u8) Error!?GitDirectory {
    const path = try from(gpa, top, ".git");
    defer gpa.free(path);
    const kind = (try kindOf(io, dir, path, true)) orelse return null;
    // Anything else named so is no repository, and git looks further up, as it
    // does past one that may not be looked into.
    if (kind == .directory) return shared(gpa, io, dir, top, ".git");
    if (kind != .file) return null;
    const text = (try pointer(gpa, io, dir, path)) orelse return null;
    defer gpa.free(text);
    const named = std.mem.cutPrefix(u8, text, "gitdir: ") orelse return error.InvalidGitFile;
    if (named.len == 0) return error.InvalidGitFile;
    return (try shared(gpa, io, dir, top, named)) orelse error.InvalidGitFile;
}

/// `git` and its common directory, or null where it is no repository: `is_git_directory` asks
/// for a `HEAD`, and for `objects` and `refs` in the common directory.
fn shared(gpa: Allocator, io: Io, dir: Io.Dir, top: []const u8, git: []const u8) Error!?GitDirectory {
    // The name alone: as a link it may lead to a branch with no commit yet.
    if (try partOf(gpa, io, dir, top, git, "/HEAD", false) == null) return null;
    const own = try gpa.dupe(u8, git);
    errdefer gpa.free(own);
    const common = common: {
        const path = try std.mem.concat(gpa, u8, &.{ if (Io.Dir.path.isAbsolute(git)) "" else top, git, "/commondir" });
        defer gpa.free(path);
        const named = (try pointer(gpa, io, dir, path)) orelse break :common try gpa.dupe(u8, git);
        defer gpa.free(named);
        const below = try std.mem.concat(gpa, u8, &.{ git, "/" });
        defer gpa.free(below);
        break :common try from(gpa, below, named);
    };
    errdefer gpa.free(common);
    for ([_][]const u8{ "/objects", "/refs" }) |name| {
        if (try partOf(gpa, io, dir, top, common, name, true) == .directory) continue;
        gpa.free(common);
        gpa.free(own);
        return null;
    }
    return .{ .own = own, .common = common };
}

/// What `name` is in `git`, a git directory from `top`; null where it is not there.
fn partOf(gpa: Allocator, io: Io, dir: Io.Dir, top: []const u8, git: []const u8, name: []const u8, follow: bool) Error!?Io.File.Kind {
    const path = try std.mem.concat(gpa, u8, &.{ if (Io.Dir.path.isAbsolute(git)) "" else top, git, name });
    defer gpa.free(path);
    return kindOf(io, dir, path, follow);
}

/// What is at `path`, or null where nothing is that may be looked at: git takes
/// a failed look for that.
fn kindOf(io: Io, dir: Io.Dir, path: []const u8, follow: bool) Io.Dir.StatFileError!?Io.File.Kind {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = follow }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied => return null,
        else => return err,
    };
    return stat.kind;
}

/// The text of a file that names a directory, without the line ends that finish it. Owned.
fn pointer(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) Error!?[]u8 {
    const text = (try input.file(io, dir, path, gpa, .fromRaw(max_pointer), .follow)) orelse return null;
    defer gpa.free(text);
    return try gpa.dupe(u8, std.mem.trimEnd(u8, text, "\r\n"));
}

/// `path` as it is where it is absolute, else below `base`, which ends in its separator or is empty. Owned.
fn from(gpa: Allocator, base: []const u8, path: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ if (Io.Dir.path.isAbsolute(path)) "" else base, path });
}

/// The two parts of the directory that holds `git/config` and `git/ignore`, or null where none is known.
fn configHome(user: User) ?[2][]const u8 {
    if (user.config_home) |path| return .{ path, "" };
    return if (user.home) |home| .{ home, "/.config" } else null;
}

/// Reads one of the user's files.
fn readBelow(reader: *gitconfig.Reader, home: ?[2][]const u8, name: []const u8) gitconfig.Error!void {
    const parts = home orelse return;
    const path = try std.mem.concat(reader.gpa, u8, &.{ parts[0], parts[1], name });
    defer reader.gpa.free(path);
    try reader.read(path, .pass);
}

/// Reads one of the repository's files.
fn readOwn(reader: *gitconfig.Reader, top: []const u8, git: []const u8, name: []const u8) gitconfig.Error!void {
    const path = try std.mem.concat(reader.gpa, u8, &.{ if (Io.Dir.path.isAbsolute(git)) "" else top, git, name });
    defer reader.gpa.free(path);
    try reader.read(path, .fail);
}

/// What the configuration says of the global ignore file, or null where it says nothing. Owned.
fn configured(reader: *const gitconfig.Reader, top: []const u8) Error!?[]u8 {
    const gpa = reader.gpa;
    const path = (try reader.excludesFile()) orelse return null;
    if (!reader.isOptional()) return path;
    errdefer gpa.free(path);
    const there = try from(gpa, top, path);
    defer gpa.free(there);
    if (try kindOf(reader.io, reader.dir.get(), there, true) != null) return path;
    gpa.free(path);
    return null;
}

/// The global ignore file: the caller's word, the configuration's, or the default of
/// gitignore(5). Null where there is none. Owned.
fn excludesFile(reader: *const gitconfig.Reader, top: []const u8, user: User) Error!?[]u8 {
    const gpa = reader.gpa;
    const path = if (user.excludes_file) |given|
        try gpa.dupe(u8, given)
    else if (try configured(reader, top)) |named|
        named
    else if (configHome(user)) |home|
        try std.mem.concat(gpa, u8, &.{ home[0], home[1], "/git/ignore" })
    else
        return null;
    if (path.len > 0) return path;
    gpa.free(path);
    return null;
}
