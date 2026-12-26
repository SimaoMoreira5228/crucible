const std = @import("std");
const crucible = @import("crucible");
const image = @import("sdk_image");
const project = @import("project");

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
    try std.testing.expect(loaded.semantic >= 1);
    try std.testing.expectEqualStrings(sysroot, loaded.sysroot);
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), "#define PROFILE 2\n") == null);
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, "aarch64", predefines) == null);

    var image_cache = try crucible.CapsuleCache.initReadOnly(gpa, std.testing.io, loaded.capsule_dir);
    defer image_cache.deinit();
    var image_semantic = try crucible.SemanticCache.initReadOnly(gpa, std.testing.io, loaded.semantic_dir);
    defer image_semantic.deinit();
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
        .{ .emit = .ir, .semantic_cache = &image_semantic },
    ));
    try std.testing.expect(image_cache.stats().hits > 0);
    try std.testing.expect(image_semantic.stats().hits > 0);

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
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 7\nint common_value(void);\n#endif\n",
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
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 8\nint common_value(void);\n#endif\n",
    });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 7\nint common_value(void);\n#endif\n",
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

    const semantic_dir = try std.fs.path.join(arena, &.{ image_path, "semantic" });
    var semantic_directory = try std.Io.Dir.cwd().openDir(std.testing.io, semantic_dir, .{ .iterate = true });
    defer semantic_directory.close(std.testing.io);
    var semantic_iterator = semantic_directory.iterate();
    const semantic_entry = (try semantic_iterator.next(std.testing.io)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, semantic_entry.name, ".igsem"));
    const semantic_path = try std.fs.path.join(arena, &.{ semantic_dir, semantic_entry.name });
    const original_semantic = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, semantic_path, arena, .unlimited);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = semantic_path, .data = "corrupt semantic capsule" });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = semantic_path, .data = original_semantic });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);

    const manifest_path = try std.fs.path.join(arena, &.{ image_path, "index.json" });
    const manifest = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, arena, .unlimited);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = "{\"schema\":1}" });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) == null);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = manifest });
    try std.testing.expect(try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines) != null);
}

test "project build loads sdk images and falls back on corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sysroot/include");
    try tmp.dir.createDirPath(std.testing.io, "build");
    const include_dir_rel = "sysroot/include";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/project.h",
        .data = "#ifndef PROJECT_H\n#define PROJECT_H\n#define VALUE 9\nint value(void);\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "main.c",
        .data = "#include <project.h>\nint main(void) { return VALUE == 9 ? 0 : 1; }\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const sysroot = try std.fs.path.join(arena, &.{ root, "sysroot" });
    const include_dir = try std.fs.path.join(arena, &.{ root, include_dir_rel });
    const image_path = try std.fs.path.join(arena, &.{ root, "image" });
    const macros = try std.process.run(arena, std.testing.io, .{
        .argv = &.{ "cc", "-E", "-dM", "-xc", "/dev/null" },
    });
    try std.testing.expect(macros.term.success());
    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_path,
        .predefines = macros.stdout,
    }));
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "compile_commands.json",
        .data = try std.fmt.allocPrint(
            arena,
            "[{{\"directory\":\"{s}\",\"file\":\"main.c\",\"output\":\"build/main.o\",\"arguments\":[\"cc\",\"-O2\",\"-I\",\"{s}\",\"-c\",\"main.c\"]}}]",
            .{ root, include_dir },
        ),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "link.json",
        .data = "{\"output\":\"build/app\",\"inputs\":[\"build/main.o\"]}",
    });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "link.json" });
    const app_path = try std.fs.path.join(arena, &.{ root, "build/app" });
    const object_path = try std.fs.path.join(arena, &.{ root, "build/main.o" });

    const image_args = [_][]const u8{
        "build",
        commands_path,
        "--link-plan",
        link_path,
        "--sdk-image",
        image_path,
        "-j1",
    };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &image_args));
    const image_object = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, object_path, arena, .unlimited);
    const image_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());

    const clean_args = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j1" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &clean_args));
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, object_path, arena, .unlimited),
        image_object,
    );
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited),
        image_app,
    );

    const semantic_dir = try std.fs.path.join(arena, &.{ image_path, "semantic" });
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, semantic_dir, .{ .iterate = true });
    defer directory.close(std.testing.io);
    var iterator = directory.iterate();
    const entry = (try iterator.next(std.testing.io)) orelse return error.TestUnexpectedResult;
    const semantic_path = try std.fs.path.join(arena, &.{ semantic_dir, entry.name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = semantic_path, .data = "corrupt semantic" });
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &image_args));
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, object_path, arena, .unlimited),
        image_object,
    );
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited),
        image_app,
    );
}
