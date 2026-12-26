const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\int n = 100;
    \\static void fill(int rows, int cols, int m[][cols]) {
    \\    for (int i = 0; i < rows; i++)
    \\        for (int j = 0; j < cols; j++) m[i][j] = i * 10 + j;
    \\}
    \\static void show(int r, int c, int m[r][c]) {
    \\    printf("%zu %zu %zu ", sizeof m, sizeof m[0], sizeof *m / sizeof **m);
    \\    printf("%d %d %d ", m[1][2], (*(m + 1))[1], (int)((char *)(m + 1) - (char *)m));
    \\}
    \\void later(int w, int h, double cube[][w][h]);
    \\void later(int w, int h, double cube[][w][h]) {
    \\    cube[1][w - 1][h - 1] = 7;
    \\    printf("%zu %zu ", sizeof cube[0], sizeof cube[0][0]);
    \\}
    \\static void mixed(int a, long (*p)[4][a], int q[static 2][a + 1]) {
    \\    printf("%zu %zu ", sizeof *p, sizeof q[0]);
    \\}
    \\static int calls;
    \\static int bump(void) { return ++calls + 2; }
    \\static void effect(int k, char t[][bump()], char o[k++]) {
    \\    printf("%zu %d %d ", sizeof t[0], k, calls);
    \\}
    \\static void branches(int k, short t[][k > 2 ? k : 2]) { printf("%zu %d ", sizeof t[0], t[1][0]); }
    \\static void callback(int k, void (*f)(int, int, int[*][*]), int m[][k]) { f(2, k, m); }
    \\static void reassigned(int k, int m[][k]) { k = 1; printf("%zu %d ", sizeof m[0], m[1][1]); }
    \\static void addressed(int k, int m[][k]) { int *pk = &k; int (*row)[k] = m; printf("%d %d ", *pk, row[1][1]); }
    \\int main(void) {
    \\    int m[3][4];
    \\    fill(3, 4, m);
    \\    show(3, 4, m);
    \\    double cube[2][3][5];
    \\    later(3, 5, cube);
    \\    printf("%g ", cube[1][2][4]);
    \\    long x[4][3];
    \\    int q[2][4];
    \\    mixed(3, &x, q);
    \\    char t[2][8];
    \\    effect(5, t, 0);
    \\    short s[4][5] = { {0}, {9} };
    \\    branches(5, s);
    \\    callback(4, show, m);
    \\    reassigned(4, m);
    \\    addressed(4, m);
    \\    {
    \\        void local(int k, int v[][k]);
    \\        local(4, m);
    \\    }
    \\    printf("\\n");
    \\    return 0;
    \\}
    \\void local(int k, int v[][k]) { printf("%d", v[2][k - 1]); }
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

test "parameter array lengths behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "lengths.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        const result = try crucible.compile(
            gpa,
            arena,
            std.testing.io,
            "lengths.c",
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
        const object_path = try std.fmt.allocPrint(arena, "{s}/lengths{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/lengths{d}", .{ root, level });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
    }
}

test "array length misuse is diagnosed" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "void f(int a[][missing]) {}\n", "missing" },
        .{ "void f(int n) { int a[][n]; }\n", "incomplete type" },
        .{ "int a[][];\n", "array of an incomplete type" },
        .{ "int n; int a[4][n];\n", "incomplete type" },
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
