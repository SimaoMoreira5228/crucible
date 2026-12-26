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

test "persistent semantic capsules survive cache instances with lazy bodies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "persist.h",
        .data =
        \\T cell;
        \\long cell_size(void) {
        \\  return sizeof(cell);
        \\}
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
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "first.c",
            "typedef int T;\n#include <persist.h>\n_Static_assert(sizeof(cell) == 4, \"\");\n",
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        _ = try expectObject(result);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 3, .entries = 3 }, cache.stats());
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "second.c",
        "typedef long T;\n#include <persist.h>\n_Static_assert(sizeof(cell) == 8, \"\");\n",
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "second.c",
            "typedef long T;\n#include <persist.h>\n_Static_assert(sizeof(cell) == 8, \"\");\n",
            options,
            .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
        );
        const reused_ir = try expectObject(result);
        try std.testing.expectEqualStrings(clean_ir, reused_ir);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 3, .misses = 0, .entries = 3 }, cache.stats());
    }
}

test "persistent semantic capsules validate typedef scope after reload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scope.h", .data = "T cell;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "first.c",
            "typedef int T;\n#include <scope.h>\n",
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        _ = try expectObject(result);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
    }

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "second.c",
            "int T;\n#include <scope.h>\n",
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        try std.testing.expect(result == .failed);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 0, .entries = 1 }, cache.stats());
    }
}

test "persistent semantic capsules ignore corrupt files and rewrite them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "corrupt.h", .data = "int value;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try rootPath(path_arena.allocator(), &tmp);
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <corrupt.h>\n";

    const clean = blk: {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "clean.c",
            source,
            options,
            .{ .emit = .ir },
        );
        const bytes = try expectObject(result);
        break :blk try path_arena.allocator().dupe(u8, bytes);
    };

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "first.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        _ = try expectObject(result);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
    }

    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, cache_dir, .{ .iterate = true });
    defer directory.close(std.testing.io);
    var iterator = directory.iterate();
    const entry = (try iterator.next(std.testing.io)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, entry.name, ".igsem"));
    const file_path = try std.fs.path.join(path_arena.allocator(), &.{ cache_dir, entry.name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = file_path,
        .data = "corrupt semantic capsule",
    });

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "recover.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const bytes = try expectObject(result);
        try std.testing.expectEqualStrings(clean, bytes);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());
    }

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "hit.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const bytes = try expectObject(result);
        try std.testing.expectEqualStrings(clean, bytes);
        try std.testing.expectEqual(crucible.SemanticCache.Stats{ .hits = 1, .misses = 0, .entries = 1 }, cache.stats());
    }
}
