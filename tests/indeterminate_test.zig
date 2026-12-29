const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\__attribute__((noinline)) static int flagged(int want) {
    \\    int value;
    \\    char *name;
    \\    if (want) { value = want * 2; name = "set"; }
    \\    if (want) return value + name[0];
    \\    return -1;
    \\}
    \\__attribute__((noinline)) static long latched(int n) {
    \\    long previous, total = 0;
    \\    for (int i = 0; i < n; i++) {
    \\        double scale;
    \\        if (i > 0) total += previous;
    \\        if (i % 2 == 0) scale = 1.5;
    \\        if (i % 2 == 0) total += (long)(scale * 4);
    \\        previous = i;
    \\    }
    \\    return total;
    \\}
    \\__attribute__((noinline)) static int jumped(int n) {
    \\    int seen = 0;
    \\again:;
    \\    int slot;
    \\    if (seen == 0) slot = n;
    \\    if (seen++ == 0) { n += slot; goto again; }
    \\    return n;
    \\}
    \\__attribute__((noinline)) static int switched(int k) {
    \\    switch (k) {
    \\        int held;
    \\    case 1: held = 40; return held + k;
    \\    default: return k;
    \\    }
    \\}
    \\int main(void) {
    \\    printf("%d %d %ld %d %d %d\n", flagged(3), flagged(0), latched(10), jumped(21), switched(1), switched(5));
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

test "paths that skip a write still behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "indeterminate.c" });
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
                "indeterminate.c",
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
            const object_path = try std.fmt.allocPrint(arena, "{s}/indeterminate{d}{any}.o", .{ root, level, pic });
            const binary = try std.fmt.allocPrint(arena, "{s}/indeterminate{d}{any}", .{ root, level, pic });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
            _ = try run(arena, &.{ "cc", object_path, "-o", binary });
            try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
        }
    }
}

// NOTE: the loop counts in one `int` and keeps one `double`, so no block needs to be handed more of either.
test "a local declared inside a loop is not carried around it" {
    const source =
        \\double run(const int *kind, const double *value, int count) {
        \\    double total = 0;
        \\    for (int i = 0; i < count; i++) {
        \\        if (kind[i] == 1) { double a; if (kind[i] ? (a = value[i], 1) : 0) total += a; }
        \\        else if (kind[i] == 2) { double b; if (kind[i] ? (b = value[i], 1) : 0) total -= b; }
        \\    }
        \\    return total;
        \\}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "a.c", source, .{}, .{
        .emit = .ir,
        .optimization = 2,
    });
    const ir = switch (result) {
        .object => |text| text,
        .failed => return error.TestUnexpectedResult,
    };
    var lines = std.mem.splitScalar(u8, ir, '\n');
    var headers: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, "):")) continue;
        headers += 1;
        try std.testing.expect(std.mem.count(u8, line, ": f64") <= 1);
    }
    try std.testing.expect(headers > 0);
}
