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

fn exitCode(arena: std.mem.Allocator, path: []const u8) !u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = &.{path} });
    return switch (result.term) {
        .exited => |code| code,
        else => {
            std.debug.print("unexpected term for {s}: {any}\nstderr:\n{s}\n", .{ path, result.term, result.stderr });
            return error.TestUnexpectedResult;
        },
    };
}

fn compileCrucible(arena: std.mem.Allocator, source_path: []const u8, source: []const u8) ![]const u8 {
    return expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        source_path,
        source,
        .{},
        .{ .optimization = 2 },
    ));
}

const startup_asm =
    \\    .text
    \\    .global _start
    \\_start:
    \\    xor %rbp, %rbp
    \\    and $-16, %rsp
    \\    call main
    \\    mov %eax, %edi
    \\    mov $60, %eax
    \\    syscall
    \\
;

const source_a =
    \\extern long helper(long);
    \\extern long table[3];
    \\extern long message_length(void);
    \\long (*callback)(long) = helper;
    \\long compute(long index) { return table[index] + callback(index); }
    \\long main(void) {
    \\    if (message_length() != 5) return 99;
    \\    return (int)((compute(2) + compute(0)) % 100);
    \\}
    \\
;

const source_b =
    \\long table[3] = {3, 5, 7};
    \\const char message[] = "image";
    \\long helper(long index) { return table[index] * 2; }
    \\long message_length(void) { return (long)(sizeof(message) - 1); }
    \\
;

test "integrated native image matches clean linked behavior and deterministic bytes" {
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

    const object_a = try compileCrucible(arena, "image_a.c", source_a);
    const object_b = try compileCrucible(arena, "image_b.c", source_b);
    const object_a_clean = try compileCrucible(arena, "image_a.c", source_a);
    const object_b_clean = try compileCrucible(arena, "image_b.c", source_b);
    try std.testing.expectEqualSlices(u8, object_a, object_a_clean);
    try std.testing.expectEqualSlices(u8, object_b, object_b_clean);

    try std.testing.expect(crucible.capabilities() & crucible.capability.integrated_image != 0);
    const caps = crucible.image.capabilities(.x86_64_linux, .freestanding_exit_main) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(caps.executable and caps.static and caps.deterministic);
    try std.testing.expect(!caps.pie and !caps.shared and !caps.relocatable and caps.tls);
    try std.testing.expect(caps.constructors and !caps.unwind and caps.debug);
    try std.testing.expect(caps.archives and caps.weak and caps.comdat);
    try std.testing.expect(caps.builtin_start);
    try std.testing.expectEqualStrings("_start", caps.entry_symbol);
    try std.testing.expectEqualStrings("main", caps.runtime_symbol);
    try std.testing.expect(crucible.image.capabilities(.aarch64_linux, .freestanding_exit_main) == null);
    try std.testing.expect(crucible.image.capabilities(.x86_64_linux, .hosted_dynamic) == null);
    try std.testing.expect(crucible.image.capabilities(.x86_64_linux, .shared_library) == null);
    try std.testing.expectError(
        error.UnsupportedTarget,
        crucible.image.link(arena, .{
            .target = .aarch64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{.{ .object = object_a }},
        }),
    );
    try std.testing.expectError(
        error.UnsupportedProfile,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .hosted_dynamic,
            .inputs = &.{.{ .object = object_a }},
        }),
    );

    const inputs = [_]crucible.image.Input{
        .{ .object = object_a },
        .{ .object = object_b },
    };
    const linked = try crucible.image.link(arena, .{
        .target = .x86_64_linux,
        .profile = .freestanding_exit_main,
        .inputs = &inputs,
    });
    try std.testing.expect(std.mem.startsWith(u8, linked.image, "\x7fELF"));
    try std.testing.expect(linked.entry != 0);
    try std.testing.expect(linked.relocations > 0);
    const linked_again = try crucible.image.link(arena, .{
        .target = .x86_64_linux,
        .profile = .freestanding_exit_main,
        .inputs = &.{ .{ .object = object_a_clean }, .{ .object = object_b_clean } },
    });
    try std.testing.expectEqualSlices(u8, linked.image, linked_again.image);

    const image_path = try std.fs.path.join(arena, &.{ root, "integrated-image" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = image_path, .data = linked.image });
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, image_path, .fromMode(0o755), .{});
    const integrated_code = try exitCode(arena, image_path);
    try std.testing.expectEqual(@as(u8, 30), integrated_code);

    const startup_source = try std.fs.path.join(arena, &.{ root, "startup.S" });
    const startup_object = try std.fs.path.join(arena, &.{ root, "startup.o" });
    const object_a_path = try std.fs.path.join(arena, &.{ root, "a.o" });
    const object_b_path = try std.fs.path.join(arena, &.{ root, "b.o" });
    const clean_path = try std.fs.path.join(arena, &.{ root, "clean-image" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = startup_source, .data = startup_asm });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_a_path, .data = object_a });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_b_path, .data = object_b });
    try expectCommand(arena, &.{ "cc", "-c", startup_source, "-o", startup_object });
    try expectCommand(arena, &.{ "cc", "-nostdlib", "-no-pie", startup_object, object_a_path, object_b_path, "-o", clean_path });
    const clean_code = try exitCode(arena, clean_path);
    try std.testing.expectEqual(clean_code, integrated_code);
}

test "integrated image consumes mixed-tool objects and rejects unsupported features" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);

    const object_a = try compileCrucible(arena, "mixed_a.c", source_a);
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const source_path = try std.fs.path.join(arena, &.{ root, "mixed_b.c" });
        const object_path = try std.fs.path.join(arena, &.{ root, "mixed_b.o" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source_path, .data = source_b });
        try expectCommand(arena, &.{
            tool,
            "-std=c11",
            "-O2",
            "-ffreestanding",
            "-fno-pic",
            "-fno-pie",
            "-fno-asynchronous-unwind-tables",
            "-fno-stack-protector",
            "-fno-common",
            "-c",
            source_path,
            "-o",
            object_path,
        });
        const object_b = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, object_path, arena, .limited(1024 * 1024));
        const linked = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{ .{ .object = object_a }, .{ .object = object_b } },
        });
        const image_path = try std.fs.path.join(arena, &.{ root, "mixed-image" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = image_path, .data = linked.image });
        try std.Io.Dir.cwd().setFilePermissions(std.testing.io, image_path, .fromMode(0o755), .{});
        try std.testing.expectEqual(@as(u8, 30), try exitCode(arena, image_path));
    }

    try std.testing.expectError(
        error.InvalidObject,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{.{ .object = "not an ELF object" }},
        }),
    );
    const tls_object = try expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "tls_pic.c",
        "_Thread_local long tls = 3;\nlong read_tls(void) { return tls; }\nlong main(void) { return read_tls() == 3 ? 0 : 1; }\n",
        .{},
        .{ .optimization = 2, .pic = true },
    ));
    try std.testing.expectError(
        error.UnsupportedRelocation,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{.{ .object = tls_object }},
        }),
    );
    const duplicate = try compileCrucible(arena, "duplicate.c", "long main(void) { return 0; }\n");
    try std.testing.expectError(
        error.DuplicateSymbol,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{ .{ .object = duplicate }, .{ .object = duplicate } },
        }),
    );
    const undefined_object = try compileCrucible(arena, "undefined.c", "long missing(void);\nlong main(void) { return (int)missing(); }\n");
    try std.testing.expectError(
        error.UndefinedSymbol,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{.{ .object = undefined_object }},
        }),
    );
}
