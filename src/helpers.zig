//! Small questions about pattern text: which bytes are special, how much of
//! a pattern is a plain literal, and how to write a literal as a pattern.
const std = @import("std");
const expect = @import("shakedown").expect;
const syntax = @import("syntax.zig");

const Syntax = syntax.Syntax;

/// Whether `byte` has meaning in `sx` outside brackets: git's
/// `is_glob_special` for `Syntax.git` (`* ? [ \`), plus `{ } ,` with braces,
/// `{ }` with numeric ranges and `! @ + ( ) |` with extglobs, less `[` without
/// brackets and `\` without escapes.
pub fn isSpecial(byte: u8, sx: Syntax) bool {
    return switch (byte) {
        '*', '?' => true,
        '!', '@', '+', '(', ')', '|' => sx.extglob,
        '[' => sx.brackets != .none,
        '\\' => sx.escape,
        '{', '}' => sx.braces or sx.numeric_ranges,
        ',' => sx.braces,
        else => false,
    };
}

/// Length of the leading run of `pattern` with no special byte: git's
/// `simple_length`, the part a caller can compare as plain bytes.
pub fn literalPrefix(pattern: []const u8, sx: Syntax) usize {
    for (pattern, 0..) |byte, i| if (isSpecial(byte, sx)) return i;
    return pattern.len;
}

/// Why `escape` could not write a pattern.
pub const EscapeError = errors: {
    // A block, so a linter reading the declaration sees a type.
    break :errors std.Io.Writer.Error || error{
        /// `text` holds a special byte, and the syntax has neither escapes
        /// nor brackets to quote it with.
        Unrepresentable,
    };
};

/// Writes `text` as a pattern that matches exactly `text`: special bytes
/// are `\`-escaped, or put in one-member brackets (`[*]`) when the syntax
/// has no escapes, where a `!` stands bare: `[!` would open a negated
/// bracket, and the `(` that could follow is quoted. Under `root_slash` a
/// text that starts with a separator, or that `basename` would match at any
/// depth, is written after one more separator, which anchors the pattern and
/// is no part of what it matches.
///
/// What a syntax or an option adds to every pattern still holds: a
/// case-folding `Case` matches the other case of each letter, `.nfc` the other
/// spellings of a composed scalar and `alternate_separator` either separator,
/// and a text with no separator matches at any depth under `basename` without
/// `root_slash`, or under `Options.anywhere` unless a separator was written
/// before it.
pub fn escape(w: *std.Io.Writer, text: []const u8, sx: Syntax) EscapeError!void {
    if (!sx.escape and sx.brackets == .none) {
        for (text) |byte| if (isSpecial(byte, sx)) return error.Unrepresentable;
    }
    if (sx.root_slash) if (sx.separator) |sep| {
        const other = sx.alternate_separator orelse sep;
        const first = std.mem.findAny(u8, text, &.{ sep, other });
        if (first == 0 or (first == null and sx.basename)) try w.writeByte(sep);
    };
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        if (!isSpecial(byte, sx) or (byte == '!' and !sx.escape)) continue;
        try w.writeAll(text[start..i]);
        if (sx.escape) {
            try w.writeAll(&.{ '\\', byte });
        } else {
            try w.writeAll(&.{ '[', byte, ']' });
        }
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

test isSpecial {
    try std.testing.expect(isSpecial('*', .git));
    try std.testing.expect(isSpecial('\\', .git));
    try std.testing.expect(!isSpecial('{', .git));
    try std.testing.expect(isSpecial('{', .glob));
    try std.testing.expect(!isSpecial('[', .{ .brackets = .none }));
    try std.testing.expect(!isSpecial('\\', .{ .escape = false }));
}

test literalPrefix {
    try expect.equal(@as(usize, 4), literalPrefix("src/*.zig", .git));
    try expect.equal(@as(usize, 3), literalPrefix("a/b", .git));
    try expect.equal(@as(usize, 2), literalPrefix("a/{b,c}", .glob));
    try expect.equal(@as(usize, 7), literalPrefix("a/{b,c}", .git));
}
