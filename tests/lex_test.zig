const std = @import("std");
const crucible = @import("crucible");

const Kind = crucible.token.Kind;
const Scanner = crucible.Scanner;
const Source = crucible.Source;

const gpa = std.testing.allocator;

fn expectSpellings(text: []const u8, expected: []const []const u8) !void {
    var scanner = Scanner{ .text = text };
    for (expected) |spelling| {
        const found = scanner.next();
        try std.testing.expectEqualStrings(spelling, text[found.offset..][0..found.len]);
    }
    try std.testing.expectEqual(Kind.end, scanner.next().kind);
}

test "punctuators take the longest match" {
    try expectSpellings("a+++b<<=c->d...e..f<::>%:%:", &.{
        "a", "++", "+", "b", "<<=", "c", "->", "d", "...", "e", ".", ".", "f", "<:", ":>", "%:%:",
    });
}

test "preprocessing numbers, prefixed literals and universal character names" {
    try expectSpellings("1.5e+3 0x1p-2 .5 1'000'000 1..2 u8\"a\" L'\\'' u8x \\u00e9t", &.{
        "1.5e+3", "0x1p-2", ".5", "1'000'000", "1..2", "u8\"a\"", "L'\\''", "u8x", "\\u00e9t",
    });
}

test "comments are white space and lines are remembered" {
    var scanner = Scanner{ .text = "#a /* x\ny */ b // c\n d" };
    const expected = [_]struct { starts_line: bool, after_space: bool }{
        .{ .starts_line = true, .after_space = false },
        .{ .starts_line = false, .after_space = false },
        .{ .starts_line = false, .after_space = true },
        .{ .starts_line = true, .after_space = true },
    };
    for (expected) |want| {
        const found = scanner.next();
        try std.testing.expectEqual(want.starts_line, found.flags.starts_line);
        try std.testing.expectEqual(want.after_space, found.flags.after_space);
    }
    try std.testing.expectEqual(Kind.end, scanner.next().kind);
}

test "unterminated literals and comments are reported" {
    var scanner = Scanner{ .text = "\"abc\n'x\n/* y" };
    try std.testing.expectEqual(Kind.unterminated_string, scanner.next().kind);
    try std.testing.expectEqual(Kind.unterminated_character, scanner.next().kind);
    try std.testing.expectEqual(Kind.unterminated_comment, scanner.next().kind);
    try std.testing.expectEqual(Kind.end, scanner.next().kind);
}

test "splices join tokens and offsets map back to the file" {
    const bytes = "ab\\\ncd e\\\r\n\\\nf g";
    var source = try Source.init(gpa, bytes);
    defer source.deinit(gpa);
    try std.testing.expectEqualStrings("abcd ef g", source.text);
    try expectSpellings(source.text, &.{ "abcd", "ef", "g" });
    for (source.text, 0..) |byte, offset| {
        try std.testing.expectEqual(byte, bytes[source.fileOffset(@intCast(offset))]);
    }
}

test "a file without splices is not copied" {
    const bytes = "int x = '\\\\';\n";
    var source = try Source.init(gpa, bytes);
    defer source.deinit(gpa);
    try std.testing.expectEqual(bytes.ptr, source.text.ptr);
}

test "identifiers intern once and keywords are known by id" {
    var identifiers = try crucible.Identifiers.init(gpa);
    defer identifiers.deinit(gpa);

    var spelling = [_]u8{ 'c', 'o', 'u', 'n', 't' };
    const count = try identifiers.intern(gpa, &spelling);
    spelling[0] = 'm';
    const mount = try identifiers.intern(gpa, &spelling);
    try std.testing.expect(count != mount);
    try std.testing.expectEqual(count, try identifiers.intern(gpa, "count"));
    try std.testing.expectEqualStrings("count", identifiers.name(count));
    try std.testing.expectEqual(null, count.keyword());

    const loop = try identifiers.intern(gpa, "while");
    try std.testing.expectEqual(crucible.Keyword.@"while", loop.keyword());
}

test "a universal character name and its UTF-8 bytes intern to one identifier" {
    var identifiers = try crucible.Identifiers.init(gpa);
    defer identifiers.deinit(gpa);
    const plain = try identifiers.intern(gpa, "caf\u{e9}");
    try std.testing.expectEqual(plain, try identifiers.intern(gpa, "caf\\u00e9"));
    try std.testing.expectEqual(plain, try identifiers.intern(gpa, "caf\\U000000E9"));
    try std.testing.expectEqualStrings("caf\u{e9}", identifiers.name(plain));

    // NOTE: C allows neither of these to be named this way, so they stay as spelled.
    const basic = try identifiers.intern(gpa, "\\u0061");
    try std.testing.expectEqualStrings("\\u0061", identifiers.name(basic));
    const surrogate = try identifiers.intern(gpa, "\\ud800");
    try std.testing.expectEqualStrings("\\ud800", identifiers.name(surrogate));

    const xs: [300]u8 = @splat('x');
    const long = xs ++ "\\u00e9";
    const expected = try identifiers.intern(gpa, xs ++ "\u{e9}");
    try std.testing.expectEqual(expected, try identifiers.intern(gpa, long));
}
