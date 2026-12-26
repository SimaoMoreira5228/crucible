const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\static void note(int *value) { printf("c%d ", *value); }
    \\static void spoil(long (*pair)[4]) { (*pair)[0] = -1; }
    \\#define SCOPED __attribute__((cleanup(note)))
    \\struct pair { long a, b, c, d; };
    \\static void wipe(struct pair *p) { p->a = -7; }
    \\static void order(void) { SCOPED int a = 1; { SCOPED int b = 2, d = 3; } SCOPED int e = 4; }
    \\static int early(int n) { SCOPED int a = 10; if (n) { SCOPED int b = 11; return a + b; } return a; }
    \\static void loops(void) {
    \\    for (SCOPED int i = 100; i < 103; i++) {
    \\        SCOPED int body = i + 100;
    \\        if (i == 101) continue;
    \\        if (i == 102) break;
    \\    }
    \\    int n = 0;
    \\    while (n < 2) { SCOPED int w = 300 + n; n++; }
    \\    do { SCOPED int once = 400; break; } while (1);
    \\}
    \\static void jumps(void) {
    \\    int count = 0;
    \\again:
    \\    {
    \\        SCOPED int a = 500 + count;
    \\        if (++count < 3) goto again;
    \\        { SCOPED int b = 600; goto out; }
    \\    }
    \\out:
    \\    printf("out ");
    \\}
    \\static void switches(int k) {
    \\    SCOPED int outer = 700;
    \\    switch (k) {
    \\    case 0: { SCOPED int a = 701; break; }
    \\    case 1: { SCOPED int b = 702; } break;
    \\    default: { SCOPED int c = 703; return; }
    \\    }
    \\    printf("after ");
    \\}
    \\static struct pair record(void) {
    \\    __attribute__((cleanup(wipe))) struct pair value = { 1, 2, 3, 4 };
    \\    return value;
    \\}
    \\static int length(int n) {
    \\    int total = 0;
    \\    for (int i = 0; i < 1000; i++) {
    \\        long data[n];
    \\        SCOPED int mark = 0;
    \\        data[n - 1] = i;
    \\        total += (int)data[n - 1];
    \\        if (i < 999) mark = 1;
    \\        if (i < 997) { mark = 2; }
    \\        if (i < 998) continue;
    \\    }
    \\    return total;
    \\}
    \\int main(void) {
    \\    order();
    \\    printf("| %d ", early(0));
    \\    printf("| %d ", early(1));
    \\    printf("| ");
    \\    loops();
    \\    printf("| ");
    \\    jumps();
    \\    printf("| ");
    \\    for (int k = 0; k < 3; k++) switches(k);
    \\    struct pair r = record();
    \\    printf("| %ld %ld ", r.a, r.d);
    \\    int value = ({ SCOPED int inside = 800; inside + 1; });
    \\    struct pair s = ({ __attribute__((cleanup(wipe))) struct pair p = { 5, 6, 7, 8 }; p; });
    \\    printf("| %d %ld ", value, s.a);
    \\    {
    \\        __attribute__((cleanup(spoil))) long numbers[4] = { 9, 9, 9, 9 };
    \\        printf("%ld ", numbers[0]);
    \\    }
    \\    printf("| %d\n", length(64));
    \\    return 0;
    \\}
    \\
;

fn run(arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s}\n{s}\n", .{ argv[0], result.stderr });
        return error.ToolFailed;
    }
    return result.stdout;
}

test "cleanup functions run as the system compiler runs them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "cleanup.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        const result = try crucible.compile(
            gpa,
            arena,
            std.testing.io,
            "cleanup.c",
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
        const object_path = try std.fmt.allocPrint(arena, "{s}/cleanup{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/cleanup{d}", .{ root, level });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
    }
}

test "cleanup misuse is diagnosed" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "int f(void) { __attribute__((cleanup(g))) int x; return 0; }\n", "cleanup needs a declared function" },
        .{ "int g; void f(void) { __attribute__((cleanup(g))) int x; }\n", "cleanup needs a function" },
        .{ "void g(int x); void f(void) { __attribute__((cleanup(g))) int x; }\n", "takes one pointer" },
        .{ "void g(int *x); __attribute__((cleanup(g))) int x;\n", "only to automatic variables" },
        .{ "void g(int *x); void f(void) { static __attribute__((cleanup(g))) int x; }\n", "only to automatic variables" },
        .{
            "void g(int *x); void f(void) { goto in; { __attribute__((cleanup(g))) int x; in:; } }\n",
            "goto enters the scope",
        },
        .{
            "void g(int *x); void f(int k) { switch (k) { __attribute__((cleanup(g))) int x; case 0:; } }\n",
            "switch jumps into the scope",
        },
        .{ "void f(int n) { switch (n) { int a[n]; case 0:; } }\n", "switch jumps into the scope" },
        .{
            "void g(int *x); int h(void); int f(void) { __attribute__((cleanup(g))) int x; " ++
                "__attribute__((musttail)) return h(); }\n",
            "musttail cannot skip a cleanup",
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
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                if (std.mem.indexOf(u8, diagnostic.message, entry[1]) == null) {
                    std.debug.print("expected '{s}', got '{s}'\n", .{ entry[1], diagnostic.message });
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
}
