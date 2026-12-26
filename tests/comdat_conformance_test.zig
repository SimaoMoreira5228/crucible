const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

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

fn toolAvailable(arena: std.mem.Allocator, name: []const u8) bool {
    const result = std.process.run(arena, std.testing.io, .{ .argv = &.{ name, "--version" } }) catch return false;
    return result.term.success();
}

fn expectCommand(arena: std.mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            argv[0],
            result.term,
            result.stdout,
            result.stderr,
        });
        return error.ToolFailed;
    }
}

fn runExitCode(arena: std.mem.Allocator, path: []const u8) !u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = &.{path} });
    return switch (result.term) {
        .exited => |code| code,
        else => {
            std.debug.print("unexpected term for {s}: {any}\nstderr:\n{s}\n", .{ path, result.term, result.stderr });
            return error.TestUnexpectedResult;
        },
    };
}

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn writeExecutable(path: []const u8, image: []const u8) !void {
    try writeFile(path, image);
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, path, .fromMode(0o755), .{});
}

fn compileCrucibleMain(arena: std.mem.Allocator) ![]const u8 {
    return expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "comdat_main.c",
        "long comdat_fn(void);\nint main(void) { return (int)comdat_fn(); }\n",
        .{},
        .{ .optimization = 2 },
    ));
}

fn compileAssembly(
    arena: std.mem.Allocator,
    tool: []const u8,
    source_path: []const u8,
    object_path: []const u8,
    value: u32,
) !void {
    const source = try std.fmt.allocPrint(arena,
        \\.section .data.comdat_data,"awG",@progbits,comdat_data,comdat
        \\.globl comdat_data
        \\.type comdat_data,@object
        \\.size comdat_data,8
        \\comdat_data:
        \\    .quad {d}
        \\
        \\.section .text.comdat_fn,"axG",@progbits,comdat_fn,comdat
        \\.weak comdat_fn
        \\.type comdat_fn,@function
        \\comdat_fn:
        \\    movq comdat_data(%rip), %rax
        \\    ret
        \\.size comdat_fn, .-comdat_fn
        \\
    , .{value});
    try writeFile(source_path, source);
    try expectCommand(arena, &.{ tool, "-c", source_path, "-o", object_path });
}

test "COMDAT groups eliminate duplicates deterministically across GCC and Clang objects" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    if (!toolAvailable(arena, "cc")) return error.SkipZigTest;

    const caps = crucible.image.capabilities(.x86_64_linux, .freestanding_exit_main) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(caps.comdat);

    const main_object_bytes = try compileCrucibleMain(arena);
    const main_object_path = try std.fs.path.join(arena, &.{ root, "main.o" });
    try writeFile(main_object_path, main_object_bytes);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const first_source = try std.fs.path.join(arena, &.{ work, "first.s" });
        const second_source = try std.fs.path.join(arena, &.{ work, "second.s" });
        const first_object = try std.fs.path.join(arena, &.{ work, "first.o" });
        const second_object = try std.fs.path.join(arena, &.{ work, "second.o" });
        try compileAssembly(arena, tool, first_source, first_object, 7);
        try compileAssembly(arena, tool, second_source, second_object, 9);
        const first_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, first_object, arena, .limited(1024 * 1024));
        const second_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, second_object, arena, .limited(1024 * 1024));

        const first_order = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_object_bytes },
                .{ .object = first_bytes },
                .{ .object = second_bytes },
            },
        });
        const first_order_again = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_object_bytes },
                .{ .object = first_bytes },
                .{ .object = second_bytes },
            },
        });
        try std.testing.expectEqualSlices(u8, first_order.image, first_order_again.image);
        const first_order_path = try std.fs.path.join(arena, &.{ work, "integrated_first" });
        try writeExecutable(first_order_path, first_order.image);
        try std.testing.expectEqual(@as(u8, 7), try runExitCode(arena, first_order_path));
        const second_order = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_object_bytes },
                .{ .object = second_bytes },
                .{ .object = first_bytes },
            },
        });
        const second_order_path = try std.fs.path.join(arena, &.{ work, "integrated_second" });
        try writeExecutable(second_order_path, second_order.image);
        try std.testing.expectEqual(@as(u8, 9), try runExitCode(arena, second_order_path));

        const reference_first = try std.fs.path.join(arena, &.{ work, "reference_first" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object_path, first_object, second_object, "-o", reference_first });
        try std.testing.expectEqual(@as(u8, 7), try runExitCode(arena, reference_first));
        const reference_second = try std.fs.path.join(arena, &.{ work, "reference_second" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object_path, second_object, first_object, "-o", reference_second });
        try std.testing.expectEqual(@as(u8, 9), try runExitCode(arena, reference_second));
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}
