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
        .{ .optimization = 2, .pic = true },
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
        "-fPIE",
        "-ffreestanding",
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

fn findSection(image: []const u8, wanted: []const u8) ?struct { offset: usize, size: usize } {
    if (image.len < 64) return null;
    const table: usize = @intCast(readU64(image, 40));
    const entry_size: usize = readU16(image, 58);
    const count: usize = readU16(image, 60);
    const names_index: usize = readU16(image, 62);
    if (entry_size < 64 or count == 0 or names_index >= count or table + entry_size * count > image.len) return null;
    const names_offset: usize = @intCast(readU64(image, table + names_index * entry_size + 24));
    const names_size: usize = @intCast(readU64(image, table + names_index * entry_size + 32));
    if (names_offset + names_size > image.len) return null;
    const names = image[names_offset .. names_offset + names_size];
    for (1..count) |index| {
        const base = table + index * entry_size;
        const name_offset: usize = readU32(image, base);
        if (name_offset >= names_size) continue;
        const end = std.mem.indexOfScalarPos(u8, names, name_offset, 0) orelse continue;
        if (!std.mem.eql(u8, names[name_offset..end], wanted)) continue;
        return .{
            .offset = @intCast(readU64(image, base + 24)),
            .size = @intCast(readU64(image, base + 32)),
        };
    }
    return null;
}

fn validatePieImage(image: []const u8) !void {
    try std.testing.expect(image.len >= 64);
    try std.testing.expectEqual(@as(u16, 3), readU16(image, 16));
    const ph_offset: usize = @intCast(readU64(image, 32));
    const ph_entry_size: usize = readU16(image, 54);
    const ph_count: usize = readU16(image, 56);
    try std.testing.expect(ph_entry_size >= 56 and ph_offset + ph_entry_size * ph_count <= image.len);
    for (0..ph_count) |index| {
        const kind = readU32(image, ph_offset + index * ph_entry_size);
        try std.testing.expect(kind != 3);
        try std.testing.expect(kind != 7);
    }
    const rela = findSection(image, ".rela.dyn") orelse return error.TestUnexpectedResult;
    try std.testing.expect(rela.size > 0 and rela.size % 24 == 0);
    var offset = rela.offset;
    while (offset < rela.offset + rela.size) : (offset += 24) {
        try std.testing.expectEqual(@as(u64, 8), readU64(image, offset + 8));
        try std.testing.expect(readU64(image, offset) != 0);
    }
}

const pie_provider =
    \\long value = 5;
    \\long helper(long x) { return x + value; }
    \\long (*fn_ptr)(long) = helper;
    \\long *data_ptr = &value;
    \\long (*const const_fn_ptr)(long) = helper;
    \\__attribute__((constructor)) static void init_provider(void) { value = 6; }
    \\long call_provider(long x) { return fn_ptr(x) + *data_ptr + const_fn_ptr(1); }
    \\
;

const pie_main =
    \\long call_provider(long);
    \\long provided_value = 3;
    \\long *main_data_ptr = &provided_value;
    \\long (*provider_ptr)(long) = call_provider;
    \\int main(void) {
    \\    if (provider_ptr(2) != 21) return 1;
    \\    if (*main_data_ptr != 3) return 2;
    \\    return 0;
    \\}
    \\
;

test "static PIE images relocate against GCC and Clang PIE objects" {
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

    const caps = crucible.image.capabilities(.x86_64_linux, .static_pie_exit_main) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(caps.pie and caps.static and !caps.shared and !caps.relocatable and !caps.tls);
    try std.testing.expect(caps.executable and caps.constructors and caps.archives and caps.weak and caps.comdat);
    try std.testing.expect(crucible.image.capabilities(.aarch64_linux, .static_pie_exit_main) == null);

    const crucible_main = try compileCrucible(arena, "pie_main.c", pie_main);
    const crucible_provider = try compileCrucible(arena, "pie_provider.c", pie_provider);
    const tls_object = try expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "pie_tls.c",
        "_Thread_local long pie_tls = 1;\nlong main(void) { return (int)pie_tls - 1; }\n",
        .{},
        .{ .optimization = 2 },
    ));
    try std.testing.expectError(
        error.UnsupportedSection,
        crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .static_pie_exit_main,
            .inputs = &.{.{ .object = tls_object }},
        }),
    );

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const main_source = try std.fs.path.join(arena, &.{ work, "main.c" });
        const main_object = try std.fs.path.join(arena, &.{ work, "main.o" });
        try compileToolSource(arena, tool, main_source, pie_main, main_object);
        const main_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_object, arena, .limited(1024 * 1024));
        const provider_source = try std.fs.path.join(arena, &.{ work, "provider.c" });
        const provider_object = try std.fs.path.join(arena, &.{ work, "provider.o" });
        try compileToolSource(arena, tool, provider_source, pie_provider, provider_object);
        const provider_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, provider_object, arena, .limited(1024 * 1024));

        const crucible_main_path = try std.fs.path.join(arena, &.{ work, "crucible_main.o" });
        const crucible_provider_path = try std.fs.path.join(arena, &.{ work, "crucible_provider.o" });
        try writeFile(crucible_main_path, crucible_main);
        try writeFile(crucible_provider_path, crucible_provider);

        const main_crucible = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .static_pie_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .object = provider_bytes },
            },
        });
        const main_crucible_again = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .static_pie_exit_main,
            .inputs = &.{
                .{ .object = crucible_main },
                .{ .object = provider_bytes },
            },
        });
        try std.testing.expectEqualSlices(u8, main_crucible.image, main_crucible_again.image);
        try validatePieImage(main_crucible.image);
        const main_crucible_path = try std.fs.path.join(arena, &.{ work, "main_crucible" });
        try writeImage(arena, main_crucible_path, main_crucible.image);
        try expectCommand(arena, &.{main_crucible_path});

        const provider_crucible = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .static_pie_exit_main,
            .inputs = &.{
                .{ .object = main_bytes },
                .{ .object = crucible_provider },
            },
        });
        try validatePieImage(provider_crucible.image);
        const provider_crucible_path = try std.fs.path.join(arena, &.{ work, "provider_crucible" });
        try writeImage(arena, provider_crucible_path, provider_crucible.image);
        try expectCommand(arena, &.{provider_crucible_path});

        const reference_main_crucible = try std.fs.path.join(arena, &.{ work, "reference_main_crucible" });
        try expectCommand(arena, &.{ "cc", "-pie", "-O2", crucible_main_path, provider_object, "-o", reference_main_crucible });
        try expectCommand(arena, &.{reference_main_crucible});
        const reference_provider_crucible = try std.fs.path.join(arena, &.{ work, "reference_provider_crucible" });
        try expectCommand(arena, &.{ "cc", "-pie", "-O2", main_object, crucible_provider_path, "-o", reference_provider_crucible });
        try expectCommand(arena, &.{reference_provider_crucible});
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}
