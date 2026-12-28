//! The settings of git's configuration that say which ignore rules hold,
//! read from its files as git-config(1), "Syntax", and git 2.56.0's
//! `config.c` have them. No other setting is kept, no variable of the
//! environment is read, and `includeIf` is not followed.
const std = @import("std");
const aegis = @import("aegis");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = input.ReadError || error{
    /// A line git refuses, a value that is none of its kind, or files that
    /// include one another without end.
    InvalidGitConfig,
    /// A path starts with a directory only git or the caller knows: `~/`
    /// where no home directory was given, `~user/`, or `%(prefix)/`.
    UnresolvedGitPath,
};

/// How deep files may include one another: git's `MAX_INCLUDE_DEPTH`.
const max_depth = 10;
/// How many files are read for one question. git has no such bound; without one
/// ten levels that each name the next many times are read without end.
const max_files = 256;

/// Before a path that goes for unset where nothing is at it (git-config(1),
/// "pathname").
const optional_prefix = ":(optional)";

/// What the files said so far; a later file's word replaces an earlier one's.
pub const Settings = struct {
    /// `core.excludesFile` as it is written. Empty where it was set to nothing. Owned.
    excludes_file: ?[]u8 = null,
    /// `core.ignoreCase`.
    ignore_case: bool = false,
    /// `extensions.worktreeConfig`.
    worktree_config: bool = false,

    pub fn deinit(s: *Settings, gpa: Allocator) void {
        if (s.excludes_file) |path| gpa.free(path);
        s.* = undefined;
    }
};

/// Whether a file that may not be read is an error.
pub const Unreadable = enum {
    /// A repository's file.
    fail,
    /// The user's own files, which git passes over (`ACCESS_EACCES_OK`).
    pass,
};

/// Reads files into `settings`, one after another.
pub const Reader = struct {
    gpa: Allocator,
    io: Io,
    /// What relative paths start from.
    dir: aegis.own.Unowned(Io.Dir),
    /// The most bytes a file may hold.
    max: aegis.units.Bytes(u64),
    home: ?[]const u8,
    /// The file read is the repository's own, whose `extensions` hold: git asks
    /// no other file for them, and none that one includes.
    own: bool = false,
    settings: Settings = .{},
    files: usize = 0,

    pub fn deinit(r: *Reader) void {
        r.settings.deinit(r.gpa);
        r.* = undefined;
    }

    /// Reads the file at `path` and those it includes; nothing where there is none.
    pub fn read(r: *Reader, path: []const u8, unreadable: Unreadable) Error!void {
        return r.readAt(path, unreadable, 0);
    }

    // The depth bounds the recursion.
    fn readAt(r: *Reader, path: []const u8, unreadable: Unreadable, depth: usize) Error!void {
        if (depth > max_depth or r.files == max_files) return error.InvalidGitConfig;
        r.files += 1;
        const text = (input.file(r.io, r.dir.get(), path, r.gpa, r.max, .follow) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return if (unreadable == .pass) {} else err,
            else => return err,
        }) orelse return;
        defer r.gpa.free(text);
        var parser: Parser = .init(text);
        defer parser.value.deinit(r.gpa);
        while (try parser.next(r.gpa)) |setting| switch (setting.name) {
            .excludes_file => {
                const written = try r.gpa.dupe(u8, setting.value orelse return error.InvalidGitConfig);
                if (r.settings.excludes_file) |old| r.gpa.free(old);
                r.settings.excludes_file = written;
            },
            .ignore_case => r.settings.ignore_case = try boolean(setting.value),
            .worktree_config => if (r.own and depth == 0) {
                r.settings.worktree_config = try boolean(setting.value);
            },
            .include => {
                const named = try r.resolve(setting.value orelse return error.InvalidGitConfig);
                defer r.gpa.free(named);
                const included = try beside(r.gpa, path, named);
                defer r.gpa.free(included);
                try r.readAt(included, unreadable, depth + 1);
            },
        };
    }

    /// `Settings.excludes_file` with its `~/` resolved, or null where no file set it. Owned by the caller,
    /// who takes it for unset where it `isOptional` and nothing is there.
    pub fn excludesFile(r: *const Reader) Error!?[]u8 {
        const written = r.settings.excludes_file orelse return null;
        return try r.resolve(std.mem.cutPrefix(u8, written, optional_prefix) orelse written);
    }

    /// Whether `core.excludesFile` is written to hold only where its file is there.
    pub fn isOptional(r: *const Reader) bool {
        return std.mem.startsWith(u8, r.settings.excludes_file orelse return false, optional_prefix);
    }

    /// A path as git's `interpolate_path` reads it, owned.
    fn resolve(r: *const Reader, path: []const u8) Error![]u8 {
        if (std.mem.startsWith(u8, path, "%(prefix)/")) return error.UnresolvedGitPath;
        if (path.len == 0 or path[0] != '~') return r.gpa.dupe(u8, path);
        const home = r.home orelse return error.UnresolvedGitPath;
        if (path.len > 1 and path[1] != '/') return error.UnresolvedGitPath;
        return std.mem.concat(r.gpa, u8, &.{ home, path[1..] });
    }
};

/// `named`, a path in the file at `path`: relative to that file's directory. Owned.
fn beside(gpa: Allocator, path: []const u8, named: []const u8) Allocator.Error![]u8 {
    if (Io.Dir.path.isAbsolute(named)) return gpa.dupe(u8, named);
    var end = path.len;
    while (end > 0 and !Io.Dir.path.isSep(path[end - 1])) end -= 1;
    return std.mem.concat(gpa, u8, &.{ path[0..end], named });
}

/// A value as git's `git_config_bool` reads it: null is a name with no `=`.
fn boolean(value: ?[]const u8) error{InvalidGitConfig}!bool {
    const text = value orelse return true;
    if (text.len == 0) return false;
    for ([_][]const u8{ "true", "yes", "on" }) |yes| if (std.ascii.eqlIgnoreCase(text, yes)) return true;
    for ([_][]const u8{ "false", "no", "off" }) |no| if (std.ascii.eqlIgnoreCase(text, no)) return false;
    // A number may end in a unit.
    const digits = switch (text[text.len - 1]) {
        'k', 'K', 'm', 'M', 'g', 'G' => text[0 .. text.len - 1],
        else => text,
    };
    const number = std.fmt.parseInt(i64, digits, 0) catch return error.InvalidGitConfig;
    return number != 0;
}

/// A setting that is kept.
const Setting = struct {
    name: Name,
    /// Null for a name with no `=`. Borrowed until the next one is read.
    value: ?[]const u8,

    const Name = enum { excludes_file, ignore_case, worktree_config, include };
};

/// `config.c`'s `git_parse_source`, over a file's bytes.
const Parser = struct {
    text: []const u8,
    at: usize = 0,
    /// The last `take` was past the end.
    ended: bool = false,
    section: Section = .other,
    value: std.ArrayList(u8) = .empty,

    /// The sections whose settings are kept, none with a subsection.
    const Section = enum { core, extensions, include, other };

    fn init(text: []const u8) Parser {
        return .{ .text = std.mem.cutPrefix(u8, text, "\xEF\xBB\xBF") orelse text };
    }

    /// The next byte, a CR LF as one line feed, and a line feed at the end.
    fn take(p: *Parser) u8 {
        if (p.at == p.text.len) {
            p.ended = true;
            return '\n';
        }
        const c = p.text[p.at];
        p.at += 1;
        if (c == '\r' and p.at < p.text.len and p.text[p.at] == '\n') {
            p.at += 1;
            return '\n';
        }
        return c;
    }

    /// The next setting that is kept, or null at the end.
    fn next(p: *Parser, gpa: Allocator) (Allocator.Error || error{InvalidGitConfig})!?Setting {
        var comment = false;
        while (true) {
            const c = p.take();
            if (c == '\n') {
                if (p.ended) return null;
                comment = false;
            } else if (comment or isSpace(c)) {
                continue;
            } else if (c == '#' or c == ';') {
                comment = true;
            } else if (c == '[') {
                p.section = try p.header();
            } else {
                if (!std.ascii.isAlphabetic(c)) return error.InvalidGitConfig;
                if (try p.setting(gpa)) |found| return found;
            }
        }
    }

    /// `get_base_var`: a section's name, after its `[`.
    fn header(p: *Parser) error{InvalidGitConfig}!Section {
        const start = p.at;
        while (true) {
            const end = p.at;
            const c = p.take();
            if (p.ended) return error.InvalidGitConfig;
            if (c == ']') {
                const name = p.text[start..end];
                inline for (.{ Section.core, Section.extensions, Section.include }) |section| {
                    if (std.ascii.eqlIgnoreCase(name, @tagName(section))) return section;
                }
                return .other;
            }
            if (isSpace(c)) {
                try p.subsection(c);
                return .other;
            }
            if (!isKey(c) and c != '.') return error.InvalidGitConfig;
        }
    }

    /// `get_extended_base_var`: a quoted subsection and the `]`, after `first`.
    fn subsection(p: *Parser, first: u8) error{InvalidGitConfig}!void {
        var c = first;
        while (isSpace(c)) {
            if (c == '\n') return error.InvalidGitConfig;
            c = p.take();
        }
        if (c != '"') return error.InvalidGitConfig;
        while (true) {
            c = p.take();
            if (c == '"') break;
            if (c == '\\') c = p.take();
            if (c == '\n') return error.InvalidGitConfig;
        }
        if (p.take() != ']') return error.InvalidGitConfig;
    }

    /// `get_value`: the rest of a line whose name's first letter was read. Null for one that is not kept.
    fn setting(p: *Parser, gpa: Allocator) (Allocator.Error || error{InvalidGitConfig})!?Setting {
        const start = p.at - 1;
        var end = p.at;
        var c = p.take();
        while (!p.ended and isKey(c)) : (c = p.take()) end = p.at;
        const name = p.kept(p.text[start..end]);
        while (c == ' ' or c == '\t') c = p.take();
        if (c == '\n') return if (name) |found| .{ .name = found, .value = null } else null;
        if (c != '=') return error.InvalidGitConfig;
        try p.readValue(gpa);
        return if (name) |found| .{ .name = found, .value = p.value.items } else null;
    }

    fn kept(p: *const Parser, name: []const u8) ?Setting.Name {
        return switch (p.section) {
            .core => if (std.ascii.eqlIgnoreCase(name, "excludesFile")) .excludes_file else if (std.ascii.eqlIgnoreCase(name, "ignoreCase")) .ignore_case else null,
            .extensions => if (std.ascii.eqlIgnoreCase(name, "worktreeConfig")) .worktree_config else null,
            .include => if (std.ascii.eqlIgnoreCase(name, "path")) .include else null,
            .other => null,
        };
    }

    /// `parse_value`: what follows the `=`, into `value`.
    fn readValue(p: *Parser, gpa: Allocator) (Allocator.Error || error{InvalidGitConfig})!void {
        p.value.clearRetainingCapacity();
        var quoted = false;
        var comment = false;
        // Where the spaces that end the value so far start.
        var trimmed: ?usize = null;
        while (true) {
            const c = p.take();
            if (c == '\n') {
                if (quoted) return error.InvalidGitConfig;
                if (trimmed) |len| p.value.shrinkRetainingCapacity(len);
                return;
            }
            if (comment) continue;
            if (isSpace(c) and !quoted) {
                if (trimmed == null) trimmed = p.value.items.len;
                if (p.value.items.len > 0) try p.value.append(gpa, c);
                continue;
            }
            if (!quoted and (c == ';' or c == '#')) {
                comment = true;
                continue;
            }
            trimmed = null;
            switch (c) {
                '"' => quoted = !quoted,
                '\\' => switch (p.take()) {
                    // The value goes on on the next line.
                    '\n' => {},
                    't' => try p.value.append(gpa, '\t'),
                    'b' => try p.value.append(gpa, 0x08),
                    'n' => try p.value.append(gpa, '\n'),
                    '\\', '"' => |escaped| try p.value.append(gpa, escaped),
                    else => return error.InvalidGitConfig,
                },
                else => try p.value.append(gpa, c),
            }
        }
    }
};

/// git's own `isspace`.
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isKey(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

test {
    _ = @import("testing/gitconfig_test.zig");
}
