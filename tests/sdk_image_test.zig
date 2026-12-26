const std = @import("std");
const crucible = @import("crucible");
const image = @import("sdk_image");

const gpa = std.testing.allocator;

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

test "sdk image loads validated capsules and matches clean compilation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sysroot/include");
    const predefines = "#define PROFILE 1\n";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data =
        \\#ifndef COMMON_H
        \\#define COMMON_H
        \\#define BASE 7
        \\int common_value(void);
        \\#endif
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/extra.h",
        .data =
        \\#ifndef EXTRA_H
        \\#define EXTRA_H
        \\#include "common.h"
        \\#define EXTRA (BASE + 3)
        \\long extra_value(void);
        \\#endif
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/once.h",
        .data = "#pragma once\nint once_value;\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const sysroot = try std.fs.path.join(arena, &.{ root, "sysroot" });
    const include_dir = try std.fs.path.join(arena, &.{ sysroot, "include" });
    const image_path = try std.fs.path.join(arena, &.{ root, "image" });

    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_path,
        .predefines = predefines,
    }));
    const loaded = (try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), loaded.headers);
    try std.testing.expect(loaded.capsules >= 2);
    try std.testing.expectEqualStrings(sysroot, loaded.sysroot);
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), "#define PROFILE 2\n") == null);
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, "aarch64", predefines) == null);

    var image_cache = try crucible.CapsuleCache.initReadOnly(gpa, std.testing.io, loaded.capsule_dir);
    defer image_cache.deinit();
    const directories = [_][]const u8{include_dir};
    const options = crucible.Options{
        .directories = &directories,
        .predefines = predefines,
        .preprocessor_cache = &image_cache,
    };
    const source =
        \\#include <common.h>
        \\#include <extra.h>
        \\long use(void) { return EXTRA; }
        \\long both(void) { return extra_value() + common_value(); }
        \\
    ;
    var image_arena: std.heap.ArenaAllocator = .init(gpa);
    defer image_arena.deinit();
    const reused = try expectObject(try crucible.compile(
        gpa,
        image_arena.allocator(),
        std.testing.io,
        "use.c",
        source,
        options,
        .{ .emit = .ir },
    ));
    try std.testing.expect(image_cache.stats().hits > 0);

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean_options = crucible.Options{
        .directories = &directories,
        .predefines = predefines,
    };
    const clean = try expectObject(try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "use.c",
        source,
        clean_options,
        .{ .emit = .ir },
    ));
    try std.testing.expectEqualStrings(clean, reused);
}

test "sdk image rejects modified headers and corrupted bundle files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sysroot/include");
    const predefines = "#define PROFILE 1\n";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 7\n#endif\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const sysroot = try std.fs.path.join(arena, &.{ root, "sysroot" });
    const include_dir = try std.fs.path.join(arena, &.{ sysroot, "include" });
    const image_path = try std.fs.path.join(arena, &.{ root, "image" });

    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_path,
        .predefines = predefines,
    }));
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 8\n#endif\n",
    });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 7\n#endif\n",
    });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);

    const capsules_dir = try std.fs.path.join(arena, &.{ image_path, "capsules" });
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, capsules_dir, .{ .iterate = true });
    defer directory.close(std.testing.io);
    var iterator = directory.iterate();
    const entry = (try iterator.next(std.testing.io)) orelse return error.TestUnexpectedResult;
    const capsule_path = try std.fs.path.join(arena, &.{ capsules_dir, entry.name });
    const original = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, capsule_path, arena, .unlimited);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = capsule_path, .data = "corrupt capsule" });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);

    var fallback_arena: std.heap.ArenaAllocator = .init(gpa);
    defer fallback_arena.deinit();
    const directories = [_][]const u8{include_dir};
    const fallback = try expectObject(try crucible.compile(
        gpa,
        fallback_arena.allocator(),
        std.testing.io,
        "fallback.c",
        "#include <common.h>\nlong fallback(void) { return BASE; }\n",
        .{ .directories = &directories, .predefines = predefines },
        .{ .emit = .ir },
    ));
    try std.testing.expect(fallback.len > 0);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = capsule_path, .data = original });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);

    const manifest_path = try std.fs.path.join(arena, &.{ image_path, "index.json" });
    const manifest = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, arena, .unlimited);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = "{\"schema\":1}" });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = manifest });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);
}
