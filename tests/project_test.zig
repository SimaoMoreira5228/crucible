const std = @import("std");
const project = @import("project");

const gpa = std.testing.allocator;

test "project build compiles manifests with deterministic workers and explicit link plan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "include");
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/math.h",
        .data =
        \\#ifndef MATH_H
        \\#define MATH_H
        \\#define BASE 20
        \\static inline int twice(int x) {
        \\  return x * 2;
        \\}
        \\#endif
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "lib.c",
        .data =
        \\#include <math.h>
        \\int helper(void) {
        \\  return twice(BASE) / 2;
        \\}
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "main.c",
        .data =
        \\#include <math.h>
        \\int helper(void);
        \\int main(void) {
        \\  return helper() == 20 ? 0 : 1;
        \\}
        ,
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "link.json" });

    const commands_json = try std.fmt.allocPrint(arena,
        \\[
        \\  {{
        \\    "directory": "{s}",
        \\    "file": "lib.c",
        \\    "output": "build/lib.o",
        \\    "arguments": ["cc", "-O2", "-I", "include", "-c", "lib.c"]
        \\  }},
        \\  {{
        \\    "directory": "{s}",
        \\    "file": "main.c",
        \\    "command": "cc -O2 -Iinclude -c main.c -o build/main.o"
        \\  }}
        \\]
    , .{ root, root });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "compile_commands.json", .data = commands_json });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "link.json",
        .data =
        \\{
        \\  "output": "build/app",
        \\  "flags": ["-Wl,--no-undefined"],
        \\  "inputs": ["build/lib.o", "build/main.o", "-Wl,--as-needed"]
        \\}
        ,
    });

    const one = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j1" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &one));
    const lib_one = try tmp.dir.readFileAlloc(std.testing.io, "build/lib.o", arena, .unlimited);
    const main_one = try tmp.dir.readFileAlloc(std.testing.io, "build/main.o", arena, .unlimited);
    const app_one = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);

    const many = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j4" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &many));
    const lib_many = try tmp.dir.readFileAlloc(std.testing.io, "build/lib.o", arena, .unlimited);
    const main_many = try tmp.dir.readFileAlloc(std.testing.io, "build/main.o", arena, .unlimited);
    const app_many = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);
    try std.testing.expectEqualSlices(u8, lib_one, lib_many);
    try std.testing.expectEqualSlices(u8, main_one, main_many);
    try std.testing.expectEqualSlices(u8, app_one, app_many);

    const semantic_dir = try std.fs.path.join(arena, &.{ root, "semantic" });
    const verified = [_][]const u8{
        "build",
        commands_path,
        "--link-plan",
        link_path,
        "-j1",
        "--verify-capsules",
        "--semantic-cache-dir",
        semantic_dir,
    };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &verified));
    const app_verified = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);
    try std.testing.expectEqualSlices(u8, app_one, app_verified);

    const app_path = try std.fs.path.join(arena, &.{ root, "build/app" });
    const run = try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} });
    try std.testing.expect(run.term.success());
}

test "project build rejects malformed manifests and incomplete link plans" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "compile_commands.json",
        .data = "[]",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad_link.json",
        .data = "{\"output\":\"build/app\",\"inputs\":\"not-an-array\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad_commands.json",
        .data = "[{\"directory\":\".\",\"file\":\"a.c\"}]",
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const bad_commands = try std.fs.path.join(arena, &.{ root, "bad_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "bad_link.json" });

    const missing_plan = [_][]const u8{ "build", commands_path, "--link-plan", link_path };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &missing_plan));
    const missing_args = [_][]const u8{ "build", bad_commands, "--link-plan", link_path };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &missing_args));

    const bad_args = [_][]const u8{ "build", commands_path, "--link-plan" };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &bad_args));
}
