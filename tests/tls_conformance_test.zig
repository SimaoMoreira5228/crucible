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

fn writeImage(arena: std.mem.Allocator, path: []const u8, image: []const u8) !void {
    try writeFile(path, image);
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, path, .fromMode(0o755), .{});
    try expectCommand(arena, &.{path});
}

fn compileCrucible(arena: std.mem.Allocator, path: []const u8, source: []const u8) ![]const u8 {
    return expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        path,
        source,
        .{},
        .{ .optimization = 2 },
    ));
}

fn compileToolSource(
    arena: std.mem.Allocator,
    tool: []const u8,
    source_path: []const u8,
    source: []const u8,
    object_path: []const u8,
) !void {
    try writeFile(source_path, source);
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
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn hasTlsSegment(image: []const u8) bool {
    if (image.len < 64) return false;
    const table: usize = @intCast(readU64(image, 32));
    const entry_size: usize = readU16(image, 54);
    const count: usize = readU16(image, 56);
    if (entry_size < 56 or table + entry_size * count > image.len) return false;
    for (0..count) |index| {
        const offset = table + index * entry_size;
        if (readU32(image, offset) != 7) continue;
        const file_size = readU64(image, offset + 32);
        const memory_size = readU64(image, offset + 40);
        const alignment = readU64(image, offset + 48);
        return memory_size > 0 and memory_size >= file_size and alignment >= 8;
    }
    return false;
}

const tls_provider =
    \\extern _Thread_local long tls_ext;
    \\_Thread_local long tls_init = 3;
    \\_Thread_local long tls_zero;
    \\long get_init(void) { return tls_init; }
    \\long set_init(long x) { tls_init = x; return tls_init; }
    \\long get_zero(void) { return tls_zero; }
    \\long get_ext(void) { return tls_ext; }
    \\
;

const tbss_provider =
    \\_Thread_local long zero_value;
    \\long get_zero_only(void) { return zero_value; }
    \\void set_zero_only(long x) { zero_value = x; }
    \\
;

const tbss_main =
    \\_Thread_local long zero_main;
    \\long get_zero_only(void);
    \\void set_zero_only(long);
    \\int main(void) {
    \\    if (zero_main != 0) return 1;
    \\    if (get_zero_only() != 0) return 2;
    \\    set_zero_only(7);
    \\    if (get_zero_only() != 7) return 3;
    \\    zero_main = 5;
    \\    if (zero_main != 5) return 4;
    \\    return 0;
    \\}
    \\
;

const tls_main =
    \\_Thread_local long tls_ext = 9;
    \\long get_init(void);
    \\long set_init(long);
    \\long get_zero(void);
    \\long get_ext(void);
    \\int main(void) {
    \\    if (tls_ext != 9) return 1;
    \\    if (get_init() != 3) return 2;
    \\    if (set_init(5) != 5) return 3;
    \\    if (get_init() != 5) return 4;
    \\    if (get_zero() != 0) return 5;
    \\    if (get_ext() != 9) return 6;
    \\    tls_ext = 11;
    \\    if (get_ext() != 11) return 7;
    \\    return 0;
    \\}
    \\
;

test "static TLS matches GCC and Clang objects across integrated and system links" {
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
    try std.testing.expect(caps.tls);

    const crucible_main = try compileCrucible(arena, "tls_main.c", tls_main);
    const crucible_provider = try compileCrucible(arena, "tls_provider.c", tls_provider);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const main_source = try std.fs.path.join(arena, &.{ work, "main.c" });
        const main_object = try std.fs.path.join(arena, &.{ work, "main.o" });
        try compileToolSource(arena, tool, main_source, tls_main, main_object);
        const main_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_object, arena, .limited(1024 * 1024));
        const provider_source = try std.fs.path.join(arena, &.{ work, "provider.c" });
        const provider_object = try std.fs.path.join(arena, &.{ work, "provider.o" });
        try compileToolSource(arena, tool, provider_source, tls_provider, provider_object);
        const provider_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, provider_object, arena, .limited(1024 * 1024));

        const crucible_main_path = try std.fs.path.join(arena, &.{ work, "crucible_main.o" });
        const crucible_provider_path = try std.fs.path.join(arena, &.{ work, "crucible_provider.o" });
        try writeFile(crucible_main_path, crucible_main);
        try writeFile(crucible_provider_path, crucible_provider);

        const integrated_tool_provider = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .object = provider_bytes },
            },
        });
        const integrated_tool_provider_again = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .object = provider_bytes },
            },
        });
        try std.testing.expectEqualSlices(u8, integrated_tool_provider.image, integrated_tool_provider_again.image);
        try std.testing.expect(hasTlsSegment(integrated_tool_provider.image));
        try std.testing.expect(std.mem.indexOf(u8, integrated_tool_provider.image, ".tdata") != null);
        try std.testing.expect(std.mem.indexOf(u8, integrated_tool_provider.image, ".tbss") != null);
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "integrated_tool_provider" }), integrated_tool_provider.image);

        const integrated_crucible_provider = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = crucible_provider },
            },
        });
        try std.testing.expect(hasTlsSegment(integrated_crucible_provider.image));
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "integrated_crucible_provider" }), integrated_crucible_provider.image);

        const reference_tool_provider = try std.fs.path.join(arena, &.{ work, "reference_tool_provider" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", crucible_main_path, provider_object, "-o", reference_tool_provider });
        try expectCommand(arena, &.{reference_tool_provider});
        const reference_crucible_provider = try std.fs.path.join(arena, &.{ work, "reference_crucible_provider" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", main_object, crucible_provider_path, "-o", reference_crucible_provider });
        try expectCommand(arena, &.{reference_crucible_provider});

        const tbss_main_source = try std.fs.path.join(arena, &.{ work, "tbss_main.c" });
        const tbss_main_object = try std.fs.path.join(arena, &.{ work, "tbss_main.o" });
        try compileToolSource(arena, tool, tbss_main_source, tbss_main, tbss_main_object);
        const tbss_main_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tbss_main_object, arena, .limited(1024 * 1024));
        const tbss_provider_source = try std.fs.path.join(arena, &.{ work, "tbss_provider.c" });
        const tbss_provider_object = try std.fs.path.join(arena, &.{ work, "tbss_provider.o" });
        try compileToolSource(arena, tool, tbss_provider_source, tbss_provider, tbss_provider_object);
        const tbss_provider_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tbss_provider_object, arena, .limited(1024 * 1024));
        const integrated_tbss = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{
                .{ .object = tbss_main_bytes },
                .{ .object = tbss_provider_bytes },
            },
        });
        try std.testing.expect(hasTlsSegment(integrated_tbss.image));
        try writeImage(arena, try std.fs.path.join(arena, &.{ work, "integrated_tbss" }), integrated_tbss.image);
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}
