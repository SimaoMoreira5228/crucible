const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

// NOTE: each pair of operand types is tried on the ends of their ranges, into every kind of result type.
const overflow =
    \\int printf(const char *format, ...);
    \\typedef unsigned __int128 u128;
    \\typedef __int128 i128;
    \\static unsigned long long hash;
    \\static void mix(u128 result, int flag) {
    \\    hash = (hash ^ (unsigned long long)result) * 0x100000001b3ull;
    \\    hash = (hash ^ (unsigned long long)(result >> 64)) * 0x100000001b3ull;
    \\    hash = (hash ^ (unsigned long long)flag) * 0x100000001b3ull;
    \\}
    \\static volatile u128 edges[12];
    \\#define INTO(R, x, y) do { R r; int f; \
    \\    f = __builtin_add_overflow(x, y, &r); mix(r, f); \
    \\    f = __builtin_sub_overflow(x, y, &r); mix(r, f); \
    \\    f = __builtin_mul_overflow(x, y, &r); mix(r, f); } while (0)
    \\#define PAIR(name, A, B) static void name(void) { \
    \\    hash = 0; \
    \\    for (int i = 0; i < 12; i++) for (int j = 0; j < 12; j++) { \
    \\        A x = (A)edges[i]; B y = (B)edges[j]; \
    \\        INTO(signed char, x, y); INTO(unsigned short, x, y); INTO(int, x, y); INTO(unsigned, x, y); \
    \\        INTO(long, x, y); INTO(unsigned long, x, y); INTO(i128, x, y); INTO(u128, x, y); \
    \\        INTO(int, x, 1); INTO(unsigned, -7, y); \
    \\    } \
    \\    printf(#name " %llx\n", hash); }
    \\PAIR(bytes, signed char, unsigned char)
    \\PAIR(flags, _Bool, int)
    \\PAIR(ints, int, int)
    \\PAIR(mixed, int, unsigned)
    \\PAIR(unsigneds, unsigned, unsigned)
    \\PAIR(longs, long, long)
    \\PAIR(wide, unsigned long, long)
    \\PAIR(huge, unsigned long, unsigned long)
    \\PAIR(narrow, short, unsigned long)
    \\PAIR(quads, i128, i128)
    \\PAIR(crossed, i128, u128)
    \\PAIR(unsigned_quads, u128, u128)
    \\int main(void) {
    \\    u128 one = 1;
    \\    u128 values[12] = { 0, 1, 2, -one, -(one << 31), (one << 31) - 1, -(one << 63), (one << 63) - 1,
    \\        (one << 64) - 1, one << 127, (one << 127) - 1, 46341 };
    \\    for (int i = 0; i < 12; i++) edges[i] = values[i];
    \\    bytes(); flags(); ints(); mixed(); unsigneds(); longs(); wide(); huge(); narrow();
    \\    quads(); crossed(); unsigned_quads();
    \\    return 0;
    \\}
    \\
;

fn run(arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\n{s}\n", .{ argv[0], result.term, result.stderr });
        return error.ToolFailed;
    }
    return result.stdout;
}

// NOTE: compiles and runs the program, and expects the output the system compiler's build gives.
fn behavesAsSystem(program: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "program.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        const result = try crucible.compile(
            gpa,
            arena,
            std.testing.io,
            "program.c",
            program,
            .{},
            .{ .optimization = level },
        );
        const object = switch (result) {
            .object => |bytes| bytes,
            .failed => |diagnostic| {
                std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                return error.TestUnexpectedResult;
            },
        };
        const object_path = try std.fmt.allocPrint(arena, "{s}/program{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/program{d}", .{ root, level });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
    }
}

test "checked overflow builtins behave as with the system compiler" {
    try behavesAsSystem(overflow);
}
