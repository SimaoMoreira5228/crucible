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

const CapsuleRun = struct {
    output: []u8,
    warnings: usize,
};

fn runCapsule(
    cache: ?*crucible.CapsuleCache,
    directory: ?[]const u8,
    predefines: []const u8,
    source: []const u8,
) !CapsuleRun {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var directory_buffer: [1][]const u8 = undefined;
    if (directory) |path| directory_buffer[0] = path;
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{
        .directories = if (directory != null) directory_buffer[0..1] else &.{},
        .predefines = predefines,
        .preprocessor_cache = cache,
    });
    defer pp.deinit();
    try pp.start("main.c", source);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);
    while (true) {
        const token = try pp.next();
        if (token.kind == .end) break;
        if (output.items.len > 0) try output.append(gpa, ' ');
        try output.appendSlice(gpa, token.text);
    }
    return .{
        .output = try output.toOwnedSlice(gpa),
        .warnings = pp.warnings.items.len,
    };
}

test "preprocessing capsules replay ordered macro writes and warnings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "alpha.h",
        .data =
        \\#ifndef ALPHA_H
        \\#define ALPHA_H
        \\#define X 1
        \\#if X == 1
        \\#define ORDERED 1
        \\#else
        \\#define ORDERED 0
        \\#endif
        \\#undef X
        \\#define X 2
        \\#warning "capsule warning"
        \\#endif
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const source = "#include <alpha.h>\nX ORDERED\n";
    const first = try runCapsule(&cache, root, "#define X 5\n", source);
    defer gpa.free(first.output);
    try std.testing.expectEqualStrings("2 1", first.output);
    try std.testing.expectEqual(@as(usize, 1), first.warnings);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    const second = try runCapsule(&cache, root, "", source);
    defer gpa.free(second.output);
    try std.testing.expectEqualStrings("2 1", second.output);
    try std.testing.expectEqual(@as(usize, 1), second.warnings);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());

    const uncached = try runCapsule(null, root, "", source);
    defer gpa.free(uncached.output);
    try std.testing.expectEqualStrings(second.output, uncached.output);
    try std.testing.expectEqual(second.warnings, uncached.warnings);
}

test "preprocessing capsules validate macro observations and negative includes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "env.h",
        .data = "#ifdef FLAG\n#define CHOICE 1\n#else\n#define CHOICE 0\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "neg.h",
        .data = "#if __has_include(\"optional.h\")\n#define HAS 1\n#else\n#define HAS 0\n#endif\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const env_source = "#include <env.h>\nCHOICE\n";
    const flagged = try runCapsule(&cache, root, "#define FLAG 1\n", env_source);
    defer gpa.free(flagged.output);
    try std.testing.expectEqualStrings("1", flagged.output);
    const plain = try runCapsule(&cache, root, "", env_source);
    defer gpa.free(plain.output);
    try std.testing.expectEqualStrings("0", plain.output);
    const flagged_again = try runCapsule(&cache, root, "#define FLAG 1\n", env_source);
    defer gpa.free(flagged_again.output);
    try std.testing.expectEqualStrings("1", flagged_again.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 2, .entries = 2 }, cache.stats());

    const neg_source = "#include <neg.h>\nHAS\n";
    const absent = try runCapsule(&cache, root, "", neg_source);
    defer gpa.free(absent.output);
    try std.testing.expectEqualStrings("0", absent.output);
    const absent_again = try runCapsule(&cache, root, "", neg_source);
    defer gpa.free(absent_again.output);
    try std.testing.expectEqualStrings("0", absent_again.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 2, .misses = 3, .entries = 3 }, cache.stats());

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "optional.h", .data = "#define OPTIONAL 1\n" });
    const present = try runCapsule(&cache, root, "", neg_source);
    defer gpa.free(present.output);
    try std.testing.expectEqualStrings("1", present.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 2, .misses = 4, .entries = 4 }, cache.stats());

    try tmp.dir.deleteFile(std.testing.io, "optional.h");
    const removed = try runCapsule(&cache, root, "", neg_source);
    defer gpa.free(removed.output);
    try std.testing.expectEqualStrings("0", removed.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 3, .misses = 4, .entries = 4 }, cache.stats());
}

test "preprocessing capsules replay emitted tokens and macro observations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tokens.h",
        .data = "int value = FOO;\n#define LOCAL LOCAL\nLOCAL\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const source = "#include <tokens.h>\n";
    const first = try runCapsule(&cache, root, "#define FOO 9\n", source);
    defer gpa.free(first.output);
    try std.testing.expectEqualStrings("int value = 9 ; LOCAL", first.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    const hit = try runCapsule(&cache, root, "#define FOO 9\n", source);
    defer gpa.free(hit.output);
    try std.testing.expectEqualStrings(first.output, hit.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());

    const changed = try runCapsule(&cache, root, "#define FOO 8\n", source);
    defer gpa.free(changed.output);
    try std.testing.expectEqualStrings("int value = 8 ; LOCAL", changed.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 2, .entries = 2 }, cache.stats());

    const uncached = try runCapsule(null, root, "#define FOO 8\n", source);
    defer gpa.free(uncached.output);
    try std.testing.expectEqualStrings(changed.output, uncached.output);
}

test "preprocessing capsules replay nested includes and validate their content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "inner.h",
        .data = "#ifndef INNER_H\n#define INNER_H\n#define INNER 5\nint inner = INNER;\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "outer.h",
        .data = "#ifndef OUTER_H\n#define OUTER_H\n#include \"inner.h\"\n#define OUTER 6\nint outer = OUTER + INNER;\n#endif\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const source = "#include <outer.h>\nOUTER INNER\n";
    const first = try runCapsule(&cache, root, "", source);
    defer gpa.free(first.output);
    try std.testing.expectEqualStrings("int inner = 5 ; int outer = 6 + 5 ; 6 5", first.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    const hit = try runCapsule(&cache, root, "", source);
    defer gpa.free(hit.output);
    try std.testing.expectEqualStrings(first.output, hit.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "inner.h",
        .data = "#ifndef INNER_H\n#define INNER_H\n#define INNER 7\nint inner = INNER;\n#endif\n",
    });
    const changed = try runCapsule(&cache, root, "", source);
    defer gpa.free(changed.output);
    try std.testing.expectEqualStrings("int inner = 7 ; int outer = 6 + 7 ; 6 7", changed.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 2, .entries = 2 }, cache.stats());
}

test "capsules fall back when a nested header is not cacheable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "complex.h",
        .data = "#pragma once\nint complex = 3;\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "wrapper.h",
        .data = "#include \"complex.h\"\nint wrapper = complex;\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const source = "#include <wrapper.h>\n";
    for (0..2) |_| {
        const result = try runCapsule(&cache, root, "", source);
        defer gpa.free(result.output);
        try std.testing.expectEqualStrings("int complex = 3 ; int wrapper = complex ;", result.output);
    }
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 2, .entries = 0 }, cache.stats());
}

test "preprocessing capsules persist across cache instances and reject corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "#ifndef STORED_H\n#define STORED_H\n#define STORED 9\n#endif\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stored.h", .data = header });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fmt.allocPrint(path_arena.allocator(), "{s}/capsules", .{root});
    const source = "#include <stored.h>\nSTORED\n";

    {
        var cache = try crucible.CapsuleCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        const first = try runCapsule(&cache, root, "", source);
        defer gpa.free(first.output);
        try std.testing.expectEqualStrings("9", first.output);
        try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
    }
    {
        var cache = try crucible.CapsuleCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        const hit = try runCapsule(&cache, root, "", source);
        defer gpa.free(hit.output);
        try std.testing.expectEqualStrings("9", hit.output);
        try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 0, .entries = 1 }, cache.stats());
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(header, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const entry_path = try std.fmt.allocPrint(path_arena.allocator(), "{s}/{s}.igpc", .{ cache_dir, hex[0..] });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = entry_path, .data = "corrupt capsule" });

    {
        var cache = try crucible.CapsuleCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        const recovered = try runCapsule(&cache, root, "", source);
        defer gpa.free(recovered.output);
        try std.testing.expectEqualStrings("9", recovered.output);
        try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
    }
    {
        var cache = try crucible.CapsuleCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        const hit = try runCapsule(&cache, root, "", source);
        defer gpa.free(hit.output);
        try std.testing.expectEqualStrings("9", hit.output);
        try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 0, .entries = 1 }, cache.stats());
    }
}

test "failed capsule headers are not stored and retain diagnostics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.h", .data = "#error capsule failure\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    for (0..2) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{
            .directories = &.{root},
            .preprocessor_cache = &cache,
        });
        defer pp.deinit();
        try pp.start("main.c", "#include <bad.h>\n");
        try std.testing.expectError(error.PreprocessFailed, pp.next());
        try std.testing.expectEqualStrings("#error capsule failure", pp.diagnostic.message);
    }
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 0, .entries = 0 }, cache.stats());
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

test "lexical cache reuses header tokens by content across translation units" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "header.h";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = header,
        .data = "#ifndef HEADER\n#define HEADER\n#define VALUE 7\nint value = VALUE;\n#endif\n",
    });

    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directory = try std.fmt.allocPrint(path_arena.allocator(), "{s}", .{root});
    var cache = crucible.LexicalCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const run = struct {
        fn call(cache_ptr: *crucible.LexicalCache, directory_path: []const u8, expected: []const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{
                .directories = &.{directory_path},
                .cache = cache_ptr,
            });
            defer pp.deinit();
            try pp.start("main.c", "#include <header.h>\n");

            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(gpa);
            while (true) {
                const token = try pp.next();
                if (token.kind == .end) break;
                if (output.items.len > 0) try output.append(gpa, ' ');
                try output.appendSlice(gpa, token.text);
            }
            try std.testing.expectEqualStrings(expected, output.items);
        }
    }.call;

    try run(&cache, directory, "int value = 7 ;");
    try std.testing.expectEqual(crucible.LexicalCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    try run(&cache, directory, "int value = 7 ;");
    try std.testing.expectEqual(crucible.LexicalCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = header,
        .data = "#ifndef HEADER\n#define HEADER\n#define VALUE 8\nint value = VALUE;\n#endif\n",
    });
    try run(&cache, directory, "int value = 8 ;");
    try std.testing.expectEqual(crucible.LexicalCache.Stats{ .hits = 1, .misses = 2, .entries = 2 }, cache.stats());

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = header,
        .data = "#ifndef HEADER\n#define HEADER\n#define VALUE 7\nint value = VALUE;\n#endif\n",
    });
    try run(&cache, directory, "int value = 7 ;");
    try std.testing.expectEqual(crucible.LexicalCache.Stats{ .hits = 2, .misses = 2, .entries = 2 }, cache.stats());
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

test "capsules reject observed macros using nondeterministic builtins" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "builtin.h",
        .data =
        \\#if COUNT == 0
        \\#define PICK 1
        \\#else
        \\#define PICK 2
        \\#endif
        \\PICK
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const first = try runCapsule(&cache, root, "#define COUNT __COUNTER__\n", "#include <builtin.h>\n");
    defer gpa.free(first.output);
    try std.testing.expectEqualStrings("1", first.output);
    const second = try runCapsule(&cache, root, "#define COUNT __COUNTER__\n", "__COUNTER__\n#include <builtin.h>\n");
    defer gpa.free(second.output);
    try std.testing.expectEqualStrings("0 2", second.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 2, .entries = 0 }, cache.stats());
}

test "capsule cache bounds retained candidates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "variant.h", .data = "VARIANT\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    var predefine_buffer: [64]u8 = undefined;
    var expected_buffer: [32]u8 = undefined;
    for (0..70) |value| {
        const predefine = try std.fmt.bufPrint(&predefine_buffer, "#define VARIANT {d}\n", .{value});
        const result = try runCapsule(&cache, root, predefine, "#include <variant.h>\n");
        defer gpa.free(result.output);
        const expected = try std.fmt.bufPrint(&expected_buffer, "{d}", .{value});
        try std.testing.expectEqualStrings(expected, result.output);
    }
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 70, .entries = 64 }, cache.stats());

    const uncached = try runCapsule(&cache, root, "#define VARIANT 69\n", "#include <variant.h>\n");
    defer gpa.free(uncached.output);
    try std.testing.expectEqualStrings("69", uncached.output);
    const retained = try runCapsule(&cache, root, "#define VARIANT 0\n", "#include <variant.h>\n");
    defer gpa.free(retained.output);
    try std.testing.expectEqualStrings("0", retained.output);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 71, .entries = 64 }, cache.stats());
}

fn pragmaPositions(cache: ?*crucible.CapsuleCache, directory: []const u8, source: []const u8, positions: *[2]u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{
        .directories = &.{directory},
        .preprocessor_cache = cache,
    });
    defer pp.deinit();
    try pp.start("main.c", source);
    while ((try pp.next()).kind != .end) {}
    try std.testing.expectEqual(positions.len, pp.pragmas.items.len);
    for (pp.pragmas.items, positions) |pragma, *position| position.* = pragma.position;
}

test "preprocessing capsules leave pragmas where they were written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // NOTE: `plain.h` is recorded whole. `marked.h` stops being recorded at its `_Pragma`.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "plain.h",
        .data = "#ifndef PLAIN_H\n#define PLAIN_H\nint a;\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "marked.h",
        .data = "#ifndef MARKED_H\n#define MARKED_H\n" ++
            "int b; MARK\n#define AFTER 4\nint c = AFTER;\n#endif\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();

    const source = "#define MARK _Pragma(\"one\")\n#include <plain.h>\n#include <marked.h>\nint d = AFTER; _Pragma(\"two\")\n";
    var uncached: [2]u64 = undefined;
    try pragmaPositions(null, root, source, &uncached);
    for (0..2) |_| {
        var cached: [2]u64 = undefined;
        try pragmaPositions(&cache, root, source, &cached);
        try std.testing.expectEqualSlices(u64, &uncached, &cached);
    }
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 3, .entries = 1 }, cache.stats());
}
