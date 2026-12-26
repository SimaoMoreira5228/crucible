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

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn collectTree(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    relative: []const u8,
    output: *std.ArrayList([]const u8),
) !void {
    const directory_path = if (relative.len == 0) root else try std.fs.path.join(arena, &.{ root, relative });
    var directory = std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true }) catch return;
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        const path = if (relative.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fs.path.join(arena, &.{ relative, entry.name });
        if (entry.kind == .directory) {
            try collectTree(arena, io, root, path, output);
        } else {
            try output.append(arena, path);
        }
    }
}

fn expectTreesEqual(arena: std.mem.Allocator, io: std.Io, left: []const u8, right: []const u8) !void {
    var left_files: std.ArrayList([]const u8) = .empty;
    var right_files: std.ArrayList([]const u8) = .empty;
    try collectTree(arena, io, left, "", &left_files);
    try collectTree(arena, io, right, "", &right_files);
    std.mem.sort([]const u8, left_files.items, {}, stringLessThan);
    std.mem.sort([]const u8, right_files.items, {}, stringLessThan);
    try std.testing.expectEqual(left_files.items.len, right_files.items.len);
    for (left_files.items, right_files.items) |left_relative, right_relative| {
        try std.testing.expectEqualStrings(left_relative, right_relative);
        const left_path = try std.fs.path.join(arena, &.{ left, left_relative });
        const right_path = try std.fs.path.join(arena, &.{ right, right_relative });
        const left_bytes = try std.Io.Dir.cwd().readFileAlloc(io, left_path, arena, .limited(64 * 1024 * 1024));
        const right_bytes = try std.Io.Dir.cwd().readFileAlloc(io, right_path, arena, .limited(64 * 1024 * 1024));
        try std.testing.expectEqualSlices(u8, left_bytes, right_bytes);
    }
}

fn corruptStores(
    io: std.Io,
    arena: std.mem.Allocator,
    directory: []const u8,
    suffix: []const u8,
    header_len: usize,
    prefix_end: usize,
    payload_start: usize,
    digest_start: usize,
    digest_end: usize,
) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var changed: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, suffix)) continue;
        const path = try std.fs.path.join(arena, &.{ directory, entry.name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024));
        if (bytes.len <= payload_start or bytes.len < header_len) continue;
        bytes[bytes.len - 1] ^= 1;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(bytes[6..prefix_end]);
        hasher.update(bytes[payload_start..]);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        @memcpy(bytes[digest_start..digest_end], &digest);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        changed += 1;
    }
    return changed;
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

    var image_cache = try image.initCapsuleCache(gpa, std.testing.io, loaded);
    defer image_cache.deinit();
    var image_semantic = try image.initSemanticCache(gpa, std.testing.io, loaded);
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

test "sdk image generation is byte-reproducible and keyed by header content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sysroot/include/sub");
    const predefines = "#define PROFILE 1\n";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 7\nint common_value(void);\n#endif\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/sub/extra.h",
        .data = "#ifndef EXTRA_H\n#define EXTRA_H\n#include \"../common.h\"\n#define EXTRA (BASE + 3)\n#endif\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const sysroot = try std.fs.path.join(arena, &.{ root, "sysroot" });
    const image_a = try std.fs.path.join(arena, &.{ root, "image-a" });
    const image_b = try std.fs.path.join(arena, &.{ root, "image-b" });
    const image_c = try std.fs.path.join(arena, &.{ root, "image-c" });

    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_a,
        .predefines = predefines,
    }));
    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_b,
        .predefines = predefines,
    }));
    try expectTreesEqual(arena, std.testing.io, image_a, image_b);
    try std.testing.expect(!try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_a,
        .predefines = predefines,
    }));
    const loaded_a = (try image.load(arena, std.testing.io, image_a, image.hostTarget(), predefines)) orelse
        return error.TestUnexpectedResult;
    const loaded_b = (try image.load(arena, std.testing.io, image_b, image.hostTarget(), predefines)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), loaded_a.headers);
    try std.testing.expectEqual(loaded_a.capsules, loaded_b.capsules);
    try std.testing.expectEqual(loaded_a.semantic, loaded_b.semantic);
    try std.testing.expectEqual(loaded_a.capsule_index.len, loaded_a.capsules);
    try std.testing.expectEqual(loaded_a.semantic_index.len, loaded_a.semantic);

    const manifest_a_path = try std.fs.path.join(arena, &.{ image_a, "index.sha256" });
    const manifest_a = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_a_path, arena, .unlimited);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sysroot/include/common.h",
        .data = "#ifndef COMMON_H\n#define COMMON_H\n#define BASE 8\nint common_value(void);\n#endif\n",
    });
    try std.testing.expect(try image.generate(gpa, std.testing.io, arena, .{
        .sysroot = sysroot,
        .target = image.hostTarget(),
        .output = image_c,
        .predefines = predefines,
    }));
    const manifest_c_path = try std.fs.path.join(arena, &.{ image_c, "index.sha256" });
    const manifest_c = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_c_path, arena, .unlimited);
    try std.testing.expect(!std.mem.eql(u8, manifest_a, manifest_c));
    try std.testing.expect((try image.load(arena, std.testing.io, image_c, image.hostTarget(), predefines)) != null);
}

test "sdk image index defers capsule and semantic digest validation" {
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
        \\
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
        \\
        ,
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
    const source =
        \\#include <common.h>
        \\#include <extra.h>
        \\long use(void) { return EXTRA; }
        \\long both(void) { return extra_value() + common_value(); }
        \\
    ;
    const directories = [_][]const u8{include_dir};
    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try expectObject(try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "use.c",
        source,
        .{ .directories = &directories, .predefines = predefines },
        .{ .emit = .ir },
    ));

    const capsules_dir = try std.fs.path.join(arena, &.{ image_path, "capsules" });
    const canonical_corrupted = try corruptStores(std.testing.io, arena, capsules_dir, ".igpc", 74, 38, 74, 42, 74);
    try std.testing.expect(canonical_corrupted > 0);
    const loaded_capsules = (try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines)) orelse
        return error.TestUnexpectedResult;
    var capsule_cache = try image.initCapsuleCache(gpa, std.testing.io, loaded_capsules);
    defer capsule_cache.deinit();
    var semantic_cache = try image.initSemanticCache(gpa, std.testing.io, loaded_capsules);
    defer semantic_cache.deinit();
    var reused_arena: std.heap.ArenaAllocator = .init(gpa);
    defer reused_arena.deinit();
    const capsule_fallback = try expectObject(try crucible.compile(
        gpa,
        reused_arena.allocator(),
        std.testing.io,
        "use.c",
        source,
        .{
            .directories = &directories,
            .predefines = predefines,
            .preprocessor_cache = &capsule_cache,
        },
        .{ .emit = .ir, .semantic_cache = &semantic_cache },
    ));
    try std.testing.expectEqualStrings(clean, capsule_fallback);
    try std.testing.expectEqual(@as(usize, 0), capsule_cache.stats().hits);
    try std.testing.expect(capsule_cache.stats().misses > 0);

    const restored_capsules = try corruptStores(std.testing.io, arena, capsules_dir, ".igpc", 74, 38, 74, 42, 74);
    try std.testing.expectEqual(canonical_corrupted, restored_capsules);
    const semantic_dir = try std.fs.path.join(arena, &.{ image_path, "semantic" });
    const semantic_corrupted = try corruptStores(std.testing.io, arena, semantic_dir, ".igsem", 51, 19, 51, 19, 51);
    try std.testing.expect(semantic_corrupted > 0);
    const loaded_semantic = (try image.load(arena, std.testing.io, image_path, image.hostTarget(), predefines)) orelse
        return error.TestUnexpectedResult;
    var restored_capsule_cache = try image.initCapsuleCache(gpa, std.testing.io, loaded_semantic);
    defer restored_capsule_cache.deinit();
    var corrupted_semantic_cache = try image.initSemanticCache(gpa, std.testing.io, loaded_semantic);
    defer corrupted_semantic_cache.deinit();
    var semantic_arena: std.heap.ArenaAllocator = .init(gpa);
    defer semantic_arena.deinit();
    const semantic_fallback = try expectObject(try crucible.compile(
        gpa,
        semantic_arena.allocator(),
        std.testing.io,
        "use.c",
        source,
        .{
            .directories = &directories,
            .predefines = predefines,
            .preprocessor_cache = &restored_capsule_cache,
        },
        .{ .emit = .ir, .semantic_cache = &corrupted_semantic_cache },
    ));
    try std.testing.expectEqualStrings(clean, semantic_fallback);
    try std.testing.expectEqual(@as(usize, 0), corrupted_semantic_cache.stats().hits);
    _ = try corruptStores(std.testing.io, arena, semantic_dir, ".igsem", 51, 19, 51, 19, 51);
}
