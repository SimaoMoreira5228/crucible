const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

// NOTE: `nowhere` is not defined, so this links only when every call to it is dropped.
const program =
    \\int printf(const char *format, ...);
    \\void nowhere(void);
    \\static int calls;
    \\static int count(void) { return ++calls; }
    \\enum { off = 0, on = 1 };
    \\int main(void) {
    \\    int n = 0;
    \\    if (off) nowhere();
    \\    if (sizeof(int) == 2) nowhere(); else n += 1;
    \\    while (0) nowhere();
    \\    do n += 10; while (0);
    \\    n += off ? (nowhere(), 1) : 100;
    \\    if (off && count()) nowhere();
    \\    if (on || count()) n += 1000;
    \\    if (__builtin_constant_p(5) && !on) nowhere();
    \\    if (0) { inside: n += 10000; }
    \\    if (n < 20000) goto inside;
    \\    int length = 3;
    \\    if (sizeof(int[length++]) > 0) n += 0;
    \\    if (sizeof(int[count()]) > 0) n += 0;
    \\    printf("%d %d %d\n", n, calls, length);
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

test "constant conditions drop their dead arms at every level" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    for ([_]u8{ 0, 2 }) |level| {
        const result = try crucible.compile(
            gpa,
            arena,
            std.testing.io,
            "condition.c",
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
        const object_path = try std.fmt.allocPrint(arena, "{s}/condition{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/condition{d}", .{ root, level });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings("21111 1 4\n", try run(arena, &.{binary}));
    }
}
