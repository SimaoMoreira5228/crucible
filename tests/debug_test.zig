const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;
const io = std.testing.io;

const source =
    \\typedef struct node { int value; struct node *next; } node_t;
    \\union word { unsigned u; float f; };
    \\struct flags { unsigned a : 3; int b : 5; };
    \\enum color { RED, GREEN = 5, BLUE };
    \\struct point { int x, y; };
    \\int counter = 3;
    \\static int work(node_t head, long n, struct point p) {
    \\    node_t second = { 2, &head };
    \\    union word w = { .f = 1.5f };
    \\    struct flags fl = { 5, -3 };
    \\    enum color col = BLUE;
    \\    int matrix[2][3] = { { 1, 2, 3 }, { 4, 5, 6 } };
    \\    static int calls;
    \\    int x = 1;
    \\    head.next = &second;
    \\    {
    \\        char x = 'z';
    \\        calls += x; /* inner */
    \\    }
    \\    return x + n + p.y + w.u + fl.a + col + matrix[1][2] + head.next->value + calls + counter; /* end */
    \\}
    \\int main(void) {
    \\    node_t head = { 1, 0 };
    \\    struct point p = { 7, 8 };
    \\    return work(head, 42, p) == 0;
    \\}
    \\
;

fn lineOf(comptime marker: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const end = std.mem.indexOf(u8, source, marker).?;
    return std.fmt.comptimePrint("{d}", .{std.mem.count(u8, source[0..end], "\n") + 1});
}

fn run(arena: std.mem.Allocator, argv: []const []const u8) !?[]const u8 {
    const result = std.process.run(arena, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (!result.term.success()) return error.TestUnexpectedResult;
    return result.stdout;
}

// NOTE: null when the tools to link and to debug are not installed.
fn debugged(arena: std.mem.Allocator, optimization: u8, commands: []const []const u8) !?[]const u8 {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return null;
    const result = try crucible.compile(gpa, arena, io, "debug.c", source, .{}, .{
        .debug = true,
        .optimization = optimization,
    });
    if (result != .object) return error.TestUnexpectedResult;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "debug.o", .data = result.object });
    const object = try tmp.dir.realPathFileAlloc(io, "debug.o", arena);
    const program = try std.fmt.allocPrint(arena, "{s}.out", .{object});
    if (try run(arena, &.{ "cc", object, "-o", program }) == null) return null;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "gdb", "-nx", "-batch", "-iex", "set debuginfod enabled off" });
    for (commands) |command| {
        try argv.appendSlice(arena, &.{ "-ex", command });
    }
    try argv.append(arena, program);
    return run(arena, argv.items);
}

fn expectContains(output: []const u8, expected: []const []const u8) !void {
    for (expected) |line| {
        if (std.mem.indexOf(u8, output, line) != null) continue;
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ line, output });
        return error.TestUnexpectedResult;
    }
}

test "a debugger reads variables and types without optimization" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const output = try debugged(arena.allocator(), 0, &.{
        "break work",
        "run",
        "info args",
        "break debug.c:" ++ comptime lineOf("/* inner */"),
        "continue",
        "print x",
        "break debug.c:" ++ comptime lineOf("/* end */"),
        "continue",
        "info locals",
        "print w.f",
        "print head.next->value",
        "ptype node_t",
        "ptype fl",
        "ptype matrix",
        "print counter",
    }) orelse return error.SkipZigTest;

    try expectContains(output, &.{
        "head = {value = 1, next = 0x0}",
        "n = 42",
        "p = {x = 7, y = 8}",
        "= 122 'z'",
        "fl = {a = 5, b = -3}",
        "col = BLUE",
        "matrix = {{1, 2, 3}, {4, 5, 6}}",
        "calls = 122",
        "x = 1",
        "= 1.5",
        "= 2",
        "struct node *next;",
        "unsigned int a : 3;",
        "int b : 5;",
        "type = int [2][3]",
        "= 3",
    });
}

test "a debugger is told nothing rather than something stale with optimization" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // NOTE: `work` may be inlined away, so the only frame asked about is that of `main`.
    const output = try debugged(arena.allocator(), 2, &.{ "break main", "run", "info locals" }) orelse
        return error.SkipZigTest;

    try expectContains(output, &.{ "head = <optimized out>", "p = <optimized out>" });
}
