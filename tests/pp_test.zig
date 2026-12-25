const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn expectExpansion(source: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{});
    defer pp.deinit();
    try pp.start("test.c", source);

    var output: std.ArrayList(u8) = .empty;
    while (true) {
        const token = try pp.next();
        if (token.kind == .end) break;
        if (output.items.len > 0) try output.append(arena.allocator(), ' ');
        try output.appendSlice(arena.allocator(), token.text);
    }
    try std.testing.expectEqualStrings(expected, output.items);
}

test "a macro is not expanded inside its own replacement" {
    try expectExpansion(
        \\#define f(x) x f(x) g
        \\#define g f
        \\f(1) g(2)
    , "1 f ( 1 ) f 2 f ( 2 ) f");
}

test "stringizing and pasting use the arguments as written" {
    try expectExpansion(
        \\#define N 4
        \\#define str(x) #x
        \\#define xstr(x) str(x)
        \\#define cat(a, b) a ## b
        \\str(N +  "a\n") xstr(N) cat(N, 1) cat(, x) cat(x, ) cat(<, =)
    , "\"N + \\\"a\\\\n\\\"\" \"4\" N1 x x <=");
}

test "variable arguments and the comma before an empty list" {
    try expectExpansion(
        \\#define a(f, ...) g(f, ## __VA_ARGS__)
        \\#define b(...) h(0 __VA_OPT__(,) __VA_ARGS__)
        \\#define c(args...) i(args)
        \\a(1) a(1, 2, 3) b() b(4) c(5, 6)
    , "g ( 1 ) g ( 1 , 2 , 3 ) h ( 0 ) h ( 0 , 4 ) i ( 5 , 6 )");
}

test "conditionals follow C arithmetic" {
    try expectExpansion(
        \\#define A 1
        \\#if defined(A) && -1 < 0u
        \\wrong
        \\#elif defined B || (0 && 1 / 0) || 'a' != 97
        \\wrong
        \\#else
        \\# ifndef B
        \\right
        \\# endif
        \\#endif
        \\__LINE__
    , "right 11");
}

test "an invocation may span lines and find its parenthesis after a replacement" {
    try expectExpansion(
        \\#define id(x) x
        \\#define open id
        \\open
        \\(id(
        \\2))
    , "2");
}

test "the `__has_` operators count as defined macros" {
    try expectExpansion(
        \\#ifdef __has_include
        \\yes
        \\#endif
        \\#ifndef __has_attribute
        \\no
        \\#endif
    , "yes");
}

test "a guarded header is read once and `#include_next` goes further down the path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "first", .default_dir);
    try tmp.dir.createDir(std.testing.io, "second", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "first/a.h",
        .data = "#ifndef A\n#define A\nouter\n#include_next <a.h>\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "second/a.h", .data = "#pragma once\ninner\n" });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{
        .directories = &.{
            try std.fmt.allocPrint(arena.allocator(), "{s}/first", .{root}),
            try std.fmt.allocPrint(arena.allocator(), "{s}/second", .{root}),
        },
    });
    defer pp.deinit();
    try pp.start("main.c", "#include <a.h>\n#include <a.h>\nend\n");

    for ([_][]const u8{ "outer", "inner", "end" }) |expected| {
        try std.testing.expectEqualStrings(expected, (try pp.next()).text);
    }
}

test "`#line` renumbers what follows and renames the file" {
    try expectExpansion(
        \\a __LINE__
        \\#line 100 "other.c"
        \\__LINE__ __FILE__
        \\__LINE__
        \\#line 7
        \\__LINE__ __FILE__
    , "a 1 100 \"other.c\" 101 7 \"other.c\"");
}

test "character constants in `#if` have their C values" {
    try expectExpansion(
        \\#if '\xff' < 0 && 'ab' == 'a' * 256 + 'b' && '\101' == 65 && u'\u00e9' == 233 && L'é' == 233
        \\right
        \\#endif
    , "right");
}

test "pragmas are kept with their place in the output" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{ .timestamp = 86400 + 3661 });
    defer pp.deinit();
    try pp.start("main.c", "a\n#pragma pack(1)\nb _Pragma(\"pack()\") __DATE__ __TIME__\n");

    for ([_][]const u8{ "a", "b", "\"Jan  2 1970\"", "\"01:01:01\"" }) |expected| {
        try std.testing.expectEqualStrings(expected, (try pp.next()).text);
    }
    try std.testing.expectEqual(2, pp.pragmas.items.len);
    try std.testing.expectEqual(1, pp.pragmas.items[0].position);
    try std.testing.expectEqual(2, pp.pragmas.items[1].position);
    try std.testing.expectEqualStrings("pack", pp.pragmas.items[1].tokens[0].text);
}
