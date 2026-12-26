const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn rootPath(arena: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

fn expectObject(result: crucible.Result) ![]const u8 {
    return switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("compile failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
}

test "semantic capsules reuse declarations and rebind per-TU typedefs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "decl.h",
        .data =
        \\T cell;
        \\long cell_size(void) {
        \\  return sizeof(cell);
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "typedef int T;\n#include <decl.h>\n_Static_assert(sizeof(cell) == 4, \"\");\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(first);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 2, .entries = 2 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "typedef long T;\n#include <decl.h>\n_Static_assert(sizeof(cell) == 8, \"\");\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const second_ir = try expectObject(second);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 2, .misses = 2, .entries = 2 }, cache.stats());

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "second.c",
        "typedef long T;\n#include <decl.h>\n_Static_assert(sizeof(cell) == 8, \"\");\n",
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);
    try std.testing.expectEqualStrings(clean_ir, second_ir);
}

test "semantic capsules reject declarations parsed under a different typedef scope" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scope.h", .data = "T cell;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "typedef int T;\n#include <scope.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(first);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "int T;\n#include <scope.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(second == .failed);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
}

test "semantic capsules fall back when declaration tokens or macros change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "variant.h",
        .data =
        \\#ifdef ODD
        \\int odd(void) {
        \\  return 1;
        \\}
        \\#else
        \\int even(void) {
        \\  return 2;
        \\}
        \\#endif
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tokens.h",
        .data =
        \\typedef int word;
        \\word cell;
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var odd_arena: std.heap.ArenaAllocator = .init(gpa);
    defer odd_arena.deinit();
    const odd = try crucible.compile(
        gpa,
        odd_arena.allocator(),
        std.testing.io,
        "odd.c",
        "#include <variant.h>\n",
        .{
            .directories = &directories,
            .predefines = "#define ODD 1\n",
        },
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const odd_ir = try expectObject(odd);
    try std.testing.expect(std.mem.indexOf(u8, odd_ir, "odd") != null);
    try std.testing.expect(std.mem.indexOf(u8, odd_ir, "even") == null);

    var even_arena: std.heap.ArenaAllocator = .init(gpa);
    defer even_arena.deinit();
    const even = try crucible.compile(
        gpa,
        even_arena.allocator(),
        std.testing.io,
        "even.c",
        "#include <variant.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const even_ir = try expectObject(even);
    try std.testing.expect(std.mem.indexOf(u8, even_ir, "even") != null);
    try std.testing.expect(std.mem.indexOf(u8, even_ir, "odd") == null);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 2, .entries = 2 }, cache.stats());

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <tokens.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(first);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 4, .entries = 4 }, cache.stats());

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tokens.h",
        .data =
        \\typedef int word;
        \\word other;
        ,
    });
    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "#include <tokens.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const second_ir = try expectObject(second);
    try std.testing.expect(std.mem.indexOf(u8, second_ir, "other") != null);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 5, .entries = 5 }, cache.stats());
}

test "semantic capsules preserve per-TU tag identity and reject redefinitions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tags.h",
        .data =
        \\struct S {
        \\  int value;
        \\};
        \\static inline struct S *same(void) {
        \\  static struct S stored;
        \\  return &stored;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    for (0..2) |index| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const source = "#include <tags.h>\n";
        const path = if (index == 0) "first.c" else "second.c";
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            path,
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        _ = try expectObject(result);
    }
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 2, .misses = 2, .entries = 2 }, cache.stats());

    var conflict_arena: std.heap.ArenaAllocator = .init(gpa);
    defer conflict_arena.deinit();
    const conflict = try crucible.compile(
        gpa,
        conflict_arena.allocator(),
        std.testing.io,
        "conflict.c",
        "#include <tags.h>\nstruct S { int value; };\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(conflict == .failed);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 4, .misses = 2, .entries = 2 }, cache.stats());
}

test "semantic cache hits participate in capsule verification" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "semantic_verify.h", .data = "int value;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <semantic_verify.h>\n";

    var warm_arena: std.heap.ArenaAllocator = .init(gpa);
    defer warm_arena.deinit();
    const warm = try crucible.compile(
        gpa,
        warm_arena.allocator(),
        std.testing.io,
        "warm.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(warm);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "verify.c",
        source,
        options,
        .{
            .emit = .ir,
            .semantic_cache = &cache,
            .verify_capsules = true,
        },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "verify.c",
        source,
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
}

test "semantic capsules rebase attribute notes across token offsets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "notes.h",
        .data =
        \\int target(void) __asm__("renamed_target");
        \\int target(void) {
        \\  return 7;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <notes.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const first_ir = try expectObject(first);
    try std.testing.expect(std.mem.indexOf(u8, first_ir, "renamed_target") != null);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 2, .entries = 2 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "int prefix;\n#include <notes.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    const second_ir = try expectObject(second);
    try std.testing.expect(std.mem.indexOf(u8, second_ir, "renamed_target") != null);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 2, .misses = 2, .entries = 2 }, cache.stats());

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "second.c",
        "int prefix;\n#include <notes.h>\n",
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);
    try std.testing.expectEqualStrings(clean_ir, second_ir);
}

test "semantic capsules preserve diagnostics from replayed declarations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "diagnostic.h",
        .data =
        \\int ok;
        \\_Static_assert(0, "cached failure");
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <diagnostic.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(first == .failed);
    try std.testing.expectEqual(@as(u32, 2), first.failed.line);
    try std.testing.expect(std.mem.endsWith(u8, first.failed.path, "diagnostic.h"));
    try std.testing.expectEqualStrings("static assertion failed", first.failed.message);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 2, .entries = 2 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "int prefix;\n#include <diagnostic.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(second == .failed);
    try std.testing.expectEqual(@as(u32, 2), second.failed.line);
    try std.testing.expect(std.mem.endsWith(u8, second.failed.path, "diagnostic.h"));
    try std.testing.expectEqualStrings("static assertion failed", second.failed.message);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 2, .misses = 2, .entries = 2 }, cache.stats());
}

test "semantic capsules defer function bodies until lowering" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "body.h",
        .data =
        \\static inline int helper(int x) {
        \\  int y = x + 1;
        \\  int z = y * 2;
        \\  return z;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    var first_pp = try crucible.Preprocessor.init(gpa, first_arena.allocator(), std.testing.io, .{
        .directories = &directories,
    });
    defer first_pp.deinit();
    try first_pp.start("first.c", "#include <body.h>\n");
    var first_tokens: std.ArrayList(crucible.Token) = .empty;
    defer first_tokens.deinit(gpa);
    while (true) {
        const token = try first_pp.next();
        if (token.kind == .end) break;
        try first_tokens.append(gpa, token);
    }
    var first_parser = try crucible.Parser.init(gpa, first_arena.allocator(), &first_pp.identifiers, first_tokens.items);
    first_parser.capsule_cache = &cache;
    const first_tree = try first_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), first_tree.lazy_bodies.count());
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    var second_pp = try crucible.Preprocessor.init(gpa, second_arena.allocator(), std.testing.io, .{
        .directories = &directories,
    });
    defer second_pp.deinit();
    try second_pp.start("second.c", "#include <body.h>\n");
    var second_tokens: std.ArrayList(crucible.Token) = .empty;
    defer second_tokens.deinit(gpa);
    while (true) {
        const token = try second_pp.next();
        if (token.kind == .end) break;
        try second_tokens.append(gpa, token);
    }
    var second_parser = try crucible.Parser.init(gpa, second_arena.allocator(), &second_pp.identifiers, second_tokens.items);
    second_parser.capsule_cache = &cache;
    const second_tree = try second_parser.parse();
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
    try std.testing.expectEqual(@as(usize, 1), second_tree.lazy_bodies.count());

    const tags = second_tree.nodes.items(.tag);
    var children = second_tree.children(second_tree.root());
    var function_node: ?u32 = null;
    while (children.next()) |child| {
        if (tags[child] == .function_definition) function_node = child;
    }
    const found = function_node orelse return error.TestUnexpectedResult;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const materialized = (try second_tree.materializeBody(scratch.allocator(), found)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(crucible.ast.Tag.compound, materialized.tree.nodes.items(.tag)[materialized.body]);
    try std.testing.expectEqual(first_tree.nodes.len, second_tree.nodes.len + materialized.tree.nodes.len);
}

test "semantic capsules diagnose cached lazy function bodies per TU" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "lazy_error.h",
        .data =
        \\static inline int broken(void) {
        \\  int x;
        \\  return missing;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <lazy_error.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(first == .failed);
    try std.testing.expectEqual(@as(u32, 3), first.failed.line);
    try std.testing.expect(std.mem.endsWith(u8, first.failed.path, "lazy_error.h"));
    try std.testing.expectEqualStrings("missing is not declared", first.failed.message);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "#include <lazy_error.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(second == .failed);
    try std.testing.expectEqual(@as(u32, 3), second.failed.line);
    try std.testing.expect(std.mem.endsWith(u8, second.failed.path, "lazy_error.h"));
    try std.testing.expectEqualStrings("missing is not declared", second.failed.message);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
}

test "semantic capsules materialize lazy body notes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "body_notes.h",
        .data =
        \\static inline long packed_size(void) {
        \\  struct __attribute__((packed)) local {
        \\    char c;
        \\    long x;
        \\  };
        \\  _Static_assert(sizeof(struct local) == 9, "");
        \\  return sizeof(struct local);
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <body_notes.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(first);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "int prefix;\n#include <body_notes.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(second);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
}

test "cached deferred body validation tracks pragma pack state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "packed_body.h",
        .data =
        \\static inline int check(void) {
        \\  struct local {
        \\    char c;
        \\    long x;
        \\  };
        \\  _Static_assert(sizeof(struct local) == 16, "");
        \\  return sizeof(struct local);
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    var cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    var first_arena: std.heap.ArenaAllocator = .init(gpa);
    defer first_arena.deinit();
    const first = try crucible.compile(
        gpa,
        first_arena.allocator(),
        std.testing.io,
        "first.c",
        "#include <packed_body.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    _ = try expectObject(first);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "second.c",
        "#pragma pack(1)\n#include <packed_body.h>\n",
        options,
        .{ .emit = .ir, .semantic_cache = &cache },
    );
    try std.testing.expect(second == .failed);
    try std.testing.expectEqualStrings("static assertion failed", second.failed.message);
    try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
}
