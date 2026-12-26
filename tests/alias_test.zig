const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\static int hidden_real(int x) { return x * 3; }
    \\static inline int unused_elsewhere(void) { return 11; }
    \\int triple(int x) __attribute__((alias("hidden_real")));
    \\int eleven(void) __attribute__((alias("unused_elsewhere")));
    \\static int local_name(void) __attribute__((alias("unused_elsewhere")));
    \\int real(void) { return 5; }
    \\extern __typeof__(real) weak_name __attribute__((weak, alias("real")));
    \\int chained(void) __attribute__((alias("weak_name")));
    \\int renamed(void) __asm__("renamed_symbol");
    \\int renamed(void) { return 8; }
    \\int again(void) __attribute__((alias("renamed_symbol")));
    \\int storage = 1;
    \\extern int same_storage __attribute__((alias("storage")));
    \\static long table[2] = { 4, 5 };
    \\extern long view[2] __attribute__((alias("table")));
    \\__attribute__((noinline)) static int write_both(void) {
    \\    storage = 1;
    \\    same_storage = 2;
    \\    int first = storage;
    \\    storage = 3;
    \\    return first * 10 + same_storage;
    \\}
    \\__attribute__((noinline)) static long loop(long n) {
    \\    long total = 0;
    \\    for (long i = 0; i < n; i++) {
    \\        table[0] = i;
    \\        view[0] += 1;
    \\        total += table[0];
    \\    }
    \\    return total;
    \\}
    \\int main(void) {
    \\    int (*pointer)(int) = triple;
    \\    printf("%d %d %d %d ", triple(2), pointer(3), eleven(), local_name());
    \\    printf("%d %d %d ", weak_name(), chained(), again());
    \\    printf("%d ", write_both());
    \\    printf("%d %d %ld %ld\n", &storage == &same_storage, triple == triple, loop(100), view[1]);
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

test "aliases behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "alias.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        for ([_]bool{ false, true }) |pic| {
            const result = try crucible.compile(
                gpa,
                arena,
                std.testing.io,
                "alias.c",
                program,
                .{},
                .{ .optimization = level, .pic = pic },
            );
            const object = switch (result) {
                .object => |bytes| bytes,
                .failed => |diagnostic| {
                    std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                    return error.TestUnexpectedResult;
                },
            };
            const object_path = try std.fmt.allocPrint(arena, "{s}/alias{d}{any}.o", .{ root, level, pic });
            const binary = try std.fmt.allocPrint(arena, "{s}/alias{d}{any}", .{ root, level, pic });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
            _ = try run(arena, &.{ "cc", object_path, "-o", binary });
            try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
        }
    }
}

test "alias misuse is diagnosed" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "int f(void) __attribute__((alias(\"missing\")));\n", "must be defined in this file" },
        .{ "int g(void); int f(void) __attribute__((alias(\"g\")));\n", "must be defined in this file" },
        .{
            "int a(void) __attribute__((alias(\"b\"))); int b(void) __attribute__((alias(\"a\")));\n",
            "cycle",
        },
        .{ "int x; int y __attribute__((alias(\"x\")));\n", "extern or static" },
        .{
            "int g(void) { return 0; } void h(void) { int f(void) __attribute__((alias(\"g\"))); }\n",
            "file scope",
        },
        .{
            "int g(void) { return 0; } int f(void) __attribute__((alias(\"g\"))); int f(void) { return 1; }\n",
            "cannot also be defined",
        },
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
            .{ .emit = .ir },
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
