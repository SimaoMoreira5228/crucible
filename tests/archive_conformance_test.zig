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

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn compileCrucible(arena: std.mem.Allocator, path: []const u8, source: []const u8, optimization: u8) ![]const u8 {
    return expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        path,
        source,
        .{},
        .{ .optimization = optimization },
    ));
}

const tool_flags = [_][]const u8{
    "-std=c11",
    "-O2",
    "-ffreestanding",
    "-fno-pic",
    "-fno-pie",
    "-fno-asynchronous-unwind-tables",
    "-fno-stack-protector",
    "-fno-common",
};

fn compileToolSource(
    arena: std.mem.Allocator,
    tool: []const u8,
    source_path: []const u8,
    source: []const u8,
    object_path: []const u8,
) !void {
    try writeFile(source_path, source);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, tool);
    try argv.appendSlice(arena, &tool_flags);
    try argv.appendSlice(arena, &.{ "-c", source_path, "-o", object_path });
    try expectCommand(arena, argv.items);
}

fn createArchive(
    arena: std.mem.Allocator,
    archive_path: []const u8,
    objects: []const []const u8,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "ar", "crs", archive_path });
    try argv.appendSlice(arena, objects);
    try expectCommand(arena, argv.items);
}

fn writeImage(arena: std.mem.Allocator, path: []const u8, image: []const u8) !void {
    try writeFile(path, image);
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, path, .fromMode(0o755), .{});
    try expectCommand(arena, &.{path});
}

const archive_main_source =
    \\extern long archive_a(long);
    \\extern long archive_b(long);
    \\extern long archive_extra(long);
    \\extern long duplicate_strong(long);
    \\extern long optional(void) __attribute__((weak));
    \\long duplicate_strong(long x) { return x; }
    \\int main(void) {
    \\    long total = archive_a(3) + archive_b(4) + archive_extra(5);
    \\    if (total != 23) return 1;
    \\    if (!duplicate_strong(2)) return 2;
    \\    if (optional) return 3;
    \\    return 0;
    \\}
    \\
;

const archive_member_a =
    \\extern long archive_shared(long);
    \\long archive_a(long x) { return archive_shared(x) + 1; }
    \\
;

const archive_member_b =
    \\long archive_shared(long x) { return x * 2; }
    \\long archive_b(long x) { return x + 3; }
    \\long archive_extra(long x) { return x + 4; }
    \\
;

const archive_unused =
    \\long duplicate_strong(long x) { return x + 99; }
    \\long unused_marker(void) { return 1; }
    \\
;

const archive_weak =
    \\int optional(void) { return 9; }
    \\
;

test "static archives resolve members lazily across GCC and Clang objects" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    if (!toolAvailable(arena, "cc") or !toolAvailable(arena, "ar")) return error.SkipZigTest;

    const caps = crucible.image.capabilities(.x86_64_linux, .freestanding_exit_main) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(caps.archives and caps.weak and !caps.comdat);

    const crucible_main = try compileCrucible(arena, "archive_main.c", archive_main_source, 2);
    const crucible_a = try compileCrucible(arena, "member_a.c", archive_member_a, 2);
    const crucible_b = try compileCrucible(arena, "member_b.c", archive_member_b, 2);
    const crucible_unused = try compileCrucible(arena, "unused.c", archive_unused, 2);
    const crucible_weak = try compileCrucible(arena, "weak_member.c", archive_weak, 2);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);

        const main_source = try std.fs.path.join(arena, &.{ work, "main.c" });
        const main_object = try std.fs.path.join(arena, &.{ work, "main.o" });
        try compileToolSource(arena, tool, main_source, archive_main_source, main_object);
        const main_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_object, arena, .limited(1024 * 1024));
        const crucible_main_path = try std.fs.path.join(arena, &.{ work, "crucible_main.o" });
        try writeFile(crucible_main_path, crucible_main);

        const member_a_source = try std.fs.path.join(arena, &.{ work, "member_a.c" });
        const member_a_object = try std.fs.path.join(arena, &.{ work, "member_a.o" });
        try compileToolSource(arena, tool, member_a_source, archive_member_a, member_a_object);
        const member_b_source = try std.fs.path.join(arena, &.{ work, "member_b.c" });
        const member_b_object = try std.fs.path.join(arena, &.{ work, "member_b.o" });
        try compileToolSource(arena, tool, member_b_source, archive_member_b, member_b_object);
        const unused_source = try std.fs.path.join(arena, &.{ work, "unused.c" });
        const unused_object = try std.fs.path.join(arena, &.{ work, "unused.o" });
        try compileToolSource(arena, tool, unused_source, archive_unused, unused_object);
        const weak_source = try std.fs.path.join(arena, &.{ work, "weak_member.c" });
        const weak_object = try std.fs.path.join(arena, &.{ work, "weak_member.o" });
        try compileToolSource(arena, tool, weak_source, archive_weak, weak_object);

        const system_archive = try std.fs.path.join(arena, &.{ work, "lib_system.a" });
        try createArchive(arena, system_archive, &.{ member_a_object, member_b_object, unused_object, weak_object });
        const system_archive_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, system_archive, arena, .limited(1024 * 1024));
        const integrated_system = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .archive = system_archive_bytes },
            },
        });
        const integrated_system_path = try std.fs.path.join(arena, &.{ work, "integrated_system" });
        try writeImage(arena, integrated_system_path, integrated_system.image);
        const reference_system = try std.fs.path.join(arena, &.{ work, "reference_system" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", crucible_main_path, system_archive, "-o", reference_system });
        try expectCommand(arena, &.{reference_system});

        const crucible_a_path = try std.fs.path.join(arena, &.{ work, "crucible_a.o" });
        const crucible_b_path = try std.fs.path.join(arena, &.{ work, "crucible_b.o" });
        const crucible_unused_path = try std.fs.path.join(arena, &.{ work, "crucible_unused.o" });
        const crucible_weak_path = try std.fs.path.join(arena, &.{ work, "crucible_weak.o" });
        try writeFile(crucible_a_path, crucible_a);
        try writeFile(crucible_b_path, crucible_b);
        try writeFile(crucible_unused_path, crucible_unused);
        try writeFile(crucible_weak_path, crucible_weak);
        const crucible_archive = try std.fs.path.join(arena, &.{ work, "lib_crucible.a" });
        try createArchive(arena, crucible_archive, &.{ crucible_a_path, crucible_b_path, crucible_unused_path, crucible_weak_path });
        const crucible_archive_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, crucible_archive, arena, .limited(1024 * 1024));
        const integrated_crucible = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .archive = crucible_archive_bytes },
            },
        });
        const integrated_crucible_path = try std.fs.path.join(arena, &.{ work, "integrated_crucible" });
        try writeImage(arena, integrated_crucible_path, integrated_crucible.image);
        const reference_crucible = try std.fs.path.join(arena, &.{ work, "reference_crucible" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object, crucible_archive, "-o", reference_crucible });
        try expectCommand(arena, &.{reference_crucible});
        tested += 1;
    }
    try std.testing.expect(tested > 0);

    try std.testing.expectError(
        error.InvalidArchive,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .archive = "not an archive" },
            },
        }),
    );
}

const weak_provider =
    \\extern int optional(void) __attribute__((weak));
    \\__attribute__((weak)) long select(void) { return 1; }
    \\long weak_probe(void) { return optional ? optional() + 100 : 7; }
    \\
;

const strong_provider =
    \\long select(void) { return 2; }
    \\
;

const weak_main =
    \\long select(void);
    \\long weak_probe(void);
    \\int main(void) {
    \\    if (select() != 2) return 1;
    \\    if (weak_probe() != 7) return 2;
    \\    return 0;
    \\}
    \\
;

test "weak definitions and undefined weak references match GCC and Clang" {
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

    const crucible_weak = try compileCrucible(arena, "weak_provider.c", weak_provider, 2);
    const crucible_strong = try compileCrucible(arena, "strong_provider.c", strong_provider, 2);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const main_source = try std.fs.path.join(arena, &.{ work, "main.c" });
        const main_object = try std.fs.path.join(arena, &.{ work, "main.o" });
        try compileToolSource(arena, tool, main_source, weak_main, main_object);
        const main_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_object, arena, .limited(1024 * 1024));

        const system_weak_source = try std.fs.path.join(arena, &.{ work, "system_weak.c" });
        const system_weak_object = try std.fs.path.join(arena, &.{ work, "system_weak.o" });
        try compileToolSource(arena, tool, system_weak_source, weak_provider, system_weak_object);
        const system_weak_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, system_weak_object, arena, .limited(1024 * 1024));

        const system_strong_source = try std.fs.path.join(arena, &.{ work, "system_strong.c" });
        const system_strong_object = try std.fs.path.join(arena, &.{ work, "system_strong.o" });
        try compileToolSource(arena, tool, system_strong_source, strong_provider, system_strong_object);
        const system_strong_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, system_strong_object, arena, .limited(1024 * 1024));

        const crucible_weak_path = try std.fs.path.join(arena, &.{ work, "crucible_weak.o" });
        const crucible_strong_path = try std.fs.path.join(arena, &.{ work, "crucible_strong.o" });
        try writeFile(crucible_weak_path, crucible_weak);
        try writeFile(crucible_strong_path, crucible_strong);

        const weak_a = crucible_weak;
        const strong_b = system_strong_bytes;
        const integrated_a = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = weak_a },
                .{ .object = strong_b },
            },
        });
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "weak_a" }), integrated_a.image);

        const integrated_b = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = strong_b },
                .{ .object = weak_a },
            },
        });
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "weak_b" }), integrated_b.image);

        const integrated_c = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = system_weak_bytes },
                .{ .object = crucible_strong },
            },
        });
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "weak_c" }), integrated_c.image);

        const integrated_d = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = crucible_strong },
                .{ .object = system_weak_bytes },
            },
        });
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "weak_d" }), integrated_d.image);

        const reference_a = try std.fs.path.join(arena, &.{ work, "reference_a" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object, crucible_weak_path, system_strong_object, "-o", reference_a });
        try expectCommand(arena, &.{reference_a});
        const reference_b = try std.fs.path.join(arena, &.{ work, "reference_b" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object, system_strong_object, crucible_weak_path, "-o", reference_b });
        try expectCommand(arena, &.{reference_b});
        const reference_c = try std.fs.path.join(arena, &.{ work, "reference_c" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object, system_weak_object, crucible_strong_path, "-o", reference_c });
        try expectCommand(arena, &.{reference_c});
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}
