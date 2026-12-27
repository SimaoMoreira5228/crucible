const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const common = @embedFile("long_double/common.h");
const library = common ++ @embedFile("long_double/lib.c");
const program = common ++ @embedFile("long_double/main.c");
const bit_patterns = @embedFile("long_double/bits.c");

fn run(arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\n{s}{s}\n", .{ argv[0], result.term, result.stdout, result.stderr });
        return error.ToolFailed;
    }
    return result.stdout;
}

fn available(arena: std.mem.Allocator, compiler: []const u8) bool {
    _ = run(arena, &.{ compiler, "--version" }) catch return false;
    return true;
}

fn compileOwn(arena: std.mem.Allocator, source: []const u8, level: u8, path: []const u8) !void {
    const result = try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "long_double.c",
        source,
        .{},
        .{ .optimization = level },
    );
    switch (result) {
        .object => |bytes| try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes }),
        .failed => |diagnostic| {
            std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
            return error.TestUnexpectedResult;
        },
    }
}

test "long double constants have the x87 bit patterns" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    for ([_]u8{ 0, 2 }) |level| {
        const object = try std.fmt.allocPrint(arena, "{s}/bits{d}.o", .{ root, level });
        const executable = try std.fmt.allocPrint(arena, "{s}/bits{d}", .{ root, level });
        try compileOwn(arena, bit_patterns, level, object);
        _ = try run(arena, &.{ "cc", object, "-o", executable });
        _ = try run(arena, &.{executable});
    }
}

// NOTE: every pairing of the two files between Crucible and a system compiler has to print the same.
fn interoperate(compiler: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (!available(arena, compiler)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });
    const library_source = try std.fs.path.join(arena, &.{ root, "lib.c" });
    const program_source = try std.fs.path.join(arena, &.{ root, "main.c" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = library_source, .data = library });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = program_source, .data = program });

    var expected: ?[]const u8 = null;
    for ([_]u8{ 0, 2 }) |level| {
        const flag = try std.fmt.allocPrint(arena, "-O{d}", .{level});
        var objects: [2][2][]const u8 = undefined;
        for (&objects, [_][]const u8{ "system", "own" }) |*pair, who| {
            pair[0] = try std.fmt.allocPrint(arena, "{s}/lib-{s}{d}.o", .{ root, who, level });
            pair[1] = try std.fmt.allocPrint(arena, "{s}/main-{s}{d}.o", .{ root, who, level });
        }
        _ = try run(arena, &.{ compiler, flag, "-w", "-c", library_source, "-o", objects[0][0] });
        _ = try run(arena, &.{ compiler, flag, "-w", "-c", program_source, "-o", objects[0][1] });
        try compileOwn(arena, library, level, objects[1][0]);
        try compileOwn(arena, program, level, objects[1][1]);

        for (0..2) |of_library| {
            for (0..2) |of_program| {
                const executable = try std.fmt.allocPrint(arena, "{s}/p{d}{d}{d}", .{ root, level, of_library, of_program });
                const link = [_][]const u8{ compiler, objects[of_library][0], objects[of_program][1], "-o", executable };
                _ = try run(arena, &link);
                const output = try run(arena, &.{executable});
                if (expected) |reference| {
                    try std.testing.expectEqualStrings(reference, output);
                } else {
                    expected = output;
                }
            }
        }
    }
}

test "long double interoperates with gcc" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    try interoperate("gcc");
}

test "long double interoperates with clang" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    try interoperate("clang");
}

test "unsupported uses of long double are diagnosed" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "__float128 f(__float128 x) { return x; }", "__float128" },
        .{ "_Float128 q = 1.0;", "__float128" },
        .{ "_Atomic long double a; long double f(void) { return a; }", "atomic long double" },
        .{ "long double a, r; void f(void) { __atomic_load(&a, &r, 5); }", "atomic long double" },
        .{ "__int128 f(long double x) { return (__int128)x; }", "__int128" },
        .{ "long double f(__int128 x) { return x; }", "__int128" },
        .{ "void f(long double x) { __asm__ volatile(\"push %0\" :: \"r\"(x)); }", "inline asm operands" },
        .{ "struct s { long double x : 3; };", "bit field" },
        .{ "int f(long double x) { return x % 2; }", "invalid operands" },
        .{ "int f(long double x) { return ~x; }", "invalid operand" },
        .{ "void *f(long double x) { return (void *)x; }", "unsupported conversion" },
        .{ "int a = 1e30L;", "does not fit" },
        .{ "unsigned a = -1.5L;", "does not fit" },
        .{ "long double x = 1.0L, y = x;", "not a constant expression" },
        .{ "long double a = 0x1.0L;", "floating constant" },
        .{ "__attribute__((preserve_most)) long double f(long double x) { return x; }", "floating result width" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad.c",
            entry[0],
            .{},
            .{},
        );
        switch (result) {
            .object => {
                std.debug.print("accepted: {s}\n", .{entry[0]});
                return error.TestUnexpectedResult;
            },
            .failed => |diagnostic| {
                if (std.mem.indexOf(u8, diagnostic.message, entry[1]) == null) {
                    std.debug.print("expected '{s}', got '{s}'\n", .{ entry[1], diagnostic.message });
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
}
