//! Source layers, lowest first. Every production source has one place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "units and syntax", .patterns = &.{
        "src/unicode.zig",
        "src/unit.zig",
        "src/syntax.zig",
    } },
    .{ .name = "normalization", .patterns = &.{"src/normal.zig"} },
    .{ .name = "classes", .patterns = &.{
        "src/class.zig",
    } },
    .{ .name = "automaton", .patterns = &.{
        "src/program.zig",
    } },
    .{ .name = "parser, executor and literals", .patterns = &.{
        "src/integer.zig",
        "src/parse.zig",
        "src/nfa.zig",
        "src/strategy.zig",
        "src/direct.zig",
        "src/helpers.zig",
    } },
    .{ .name = "one-shot, DFA states, hashed and scanned literals", .patterns = &.{
        "src/match.zig",
        "src/capture.zig",
        "src/dfa.zig",
        "src/tables.zig",
        "src/scan.zig",
    } },
    .{ .name = "compiled patterns and lazy DFAs", .patterns = &.{
        "src/pattern.zig",
        "src/lazy.zig",
        "src/relative.zig",
    } },
    .{ .name = "sets", .patterns = &.{
        "src/set.zig",
    } },
    .{ .name = "line grammar", .patterns = &.{
        "src/gitignore.zig",
    } },
    .{ .name = "input and system", .patterns = &.{
        "src/input.zig",
        "src/system.zig",
    } },
    .{ .name = "git's configuration", .patterns = &.{"src/gitconfig.zig"} },
    .{ .name = "repositories", .patterns = &.{"src/repository.zig"} },
    .{ .name = "ignore stacks", .patterns = &.{"src/ignore.zig"} },
    .{ .name = "glob facade", .patterns = &.{"src/glob.zig"} },
    .{ .name = "walk's terms", .patterns = &.{"src/walk/options.zig"} },
    .{ .name = "names and results", .patterns = &.{
        "src/walk/Listing.zig",
        "src/walk/Paths.zig",
    } },
    .{ .name = "walk's decisions and collected entries", .patterns = &.{
        "src/walk/Judge.zig",
        "src/walk/Collected.zig",
    } },
    .{ .name = "depth first", .patterns = &.{"src/walk/Descent.zig"} },
    .{ .name = "walk on tasks", .patterns = &.{"src/walk/Parallel.zig"} },
    .{ .name = "walking", .patterns = &.{"src/walk.zig"} },
    .{ .name = "public", .patterns = &.{
        "src/sweep.zig",
    } },
};

pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{};

const package_references = [_]gantry.rules.ReferenceRule{
    .{
        .name = "named dependencies",
        .unresolved_only = true,
        .except_targets = &.{
            "std",
            "aegis",
            "xenoglyph",
            "shakedown",
            // The development build's test data (testdata/root.zig).
            "testdata",
            // The target, for a test that says what a platform does not do.
            "builtin",
        },
    },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const references: []const gantry.rules.ReferenceRule = &package_references;
pub const owned: []const gantry.rules.TokenRule = &durability;

pub const required = [_][]const u8{
    "src/unicode.zig",
    "src/capture.zig",
    "src/walk.zig",
    "src/direct.zig",
    "src/unit.zig",
    "src/syntax.zig",
    "src/normal.zig",
    "src/class.zig",
    "src/program.zig",
    "src/integer.zig",
    "src/parse.zig",
    "src/nfa.zig",
    "src/strategy.zig",
    "src/helpers.zig",
    "src/match.zig",
    "src/dfa.zig",
    "src/tables.zig",
    "src/scan.zig",
    "src/pattern.zig",
    "src/lazy.zig",
    "src/relative.zig",
    "src/set.zig",
    "src/gitignore.zig",
    "src/input.zig",
    "src/system.zig",
    "src/gitconfig.zig",
    "src/repository.zig",
    "src/ignore.zig",
    "src/glob.zig",
    "src/walk/options.zig",
    "src/walk/Listing.zig",
    "src/walk/Paths.zig",
    "src/walk/Judge.zig",
    "src/walk/Collected.zig",
    "src/walk/Descent.zig",
    "src/walk/Parallel.zig",
    "src/sweep.zig",
    "src/tests.zig",
};

/// Durable writes go through airlock.
const durability = [_]gantry.rules.TokenRule{.{
    .name = "durability belongs to airlock",
    .sequences = &.{
        &.{ ".", "sync", "(" },
        &.{ ".", "syncFile", "(" },
        &.{ ".", "syncDir", "(" },
        &.{ "createFileAtomic", "(" },
        &.{ "fsync", "(" },
        &.{ "fdatasync", "(" },
        &.{ "FlushFileBuffers", "(" },
    },
}};
