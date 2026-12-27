const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\struct entry { const char *name; int value; };
    \\__attribute__((section("table"), used)) static struct entry first = { "a", 1 };
    \\__attribute__((section("table"), used)) static struct entry second = { "b", 2 };
    \\extern struct entry __start_table[], __stop_table[];
    \\__attribute__((section("frozen_data"))) const int frozen = 41;
    \\__attribute__((section("zeroed_data"))) int zeroed[4];
    \\extern int later __attribute__((section("declared")));
    \\int later = 9;
    \\extern int __start_declared[];
    \\__attribute__((constructor)) static void last(void) { printf("plain "); }
    \\__attribute__((constructor(300))) static void third(void) { printf("300 "); }
    \\__attribute__((constructor(101))) static void start(void) { printf("101 "); }
    \\__attribute__((constructor(200))) static void middle(void) { printf("200 "); }
    \\__attribute__((destructor(101))) static void very_last(void) { printf("~101\n"); }
    \\__attribute__((destructor)) static void early(void) { printf("~plain "); }
    \\__attribute__((destructor(200))) static void between(void) { printf("~200 "); }
    \\__attribute__((section("moved"), noinline)) static int twice(int x) { return x * 2 + frozen; }
    \\__attribute__((section("moved"), noinline)) int scaled(int x) { return twice(x) + (int)(x * 2.5) + later; }
    \\__attribute__((section(".text.hot"), noinline)) int hot(int x) { return scaled(x) + 1; }
    \\extern char __start_moved[], __stop_moved[];
    \\int main(void) {
    \\    char *code = (char *)scaled;
    \\    printf("%d %d ", hot(3), code >= __start_moved && code < __stop_moved);
    \\    static __attribute__((section("local_state"))) int calls = 5;
    \\    int total = 0;
    \\    for (struct entry *e = __start_table; e != __stop_table; e++) total = total * 10 + e->value;
    \\    zeroed[3] = 2;
    \\    printf("%d %d %d %d %d ", total, frozen, zeroed[3] + calls, later, __start_declared[0]);
    \\    return 0;
    \\}
    \\
;

const freestanding_main =
    \\int order;
    \\__attribute__((constructor)) static void plain(void) { order = order * 10 + 3; }
    \\__attribute__((constructor(200))) static void second(void) { order = order * 10 + 2; }
    \\int main(void) { return order == 123 ? 0 : 1; }
    \\
;

const freestanding_other =
    \\extern int order;
    \\__attribute__((constructor(101))) static void first(void) { order = 1; }
    \\__attribute__((section("counter"))) int counter = 7;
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

fn compile(arena: std.mem.Allocator, source: []const u8, level: u8) ![]const u8 {
    const result = try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "section.c",
        source,
        .{},
        .{ .optimization = level },
    );
    return switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
            return error.TestUnexpectedResult;
        },
    };
}

test "sections and priorities behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "section.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        const object_path = try std.fmt.allocPrint(arena, "{s}/section{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/section{d}", .{ root, level });
        const object = try compile(arena, program, level);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
    }
}

test "the integrated linker orders constructors by priority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const linked = try crucible.image.link(arena, .{
        .target = .x86_64_linux,
        .profile = .freestanding_exit_main,
        .inputs = &.{
            .{ .object = try compile(arena, freestanding_main, 2) },
            .{ .object = try compile(arena, freestanding_other, 2) },
        },
    });
    const binary = try std.fs.path.join(arena, &.{ root, "ordered" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = binary, .data = linked.image });
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, binary, .fromMode(0o755), .{});
    _ = try run(arena, &.{binary});
}

test "section and priority misuse is diagnosed" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "__attribute__((section(\".rodata\"))) void f(void) {}\n", "a function cannot be placed in this section" },
        .{ "void f(void) { __attribute__((section(\"x\"))) int v; }\n", "static storage" },
        .{ "__attribute__((section(\".symtab\"))) int v;\n", "cannot be placed in this section" },
        .{ "__attribute__((section(\"x\"))) _Thread_local int v;\n", "thread local" },
        .{ "int v; extern int v __attribute__((section(\"x\")));\n", "first defined" },
        .{ "__attribute__((constructor(70000))) void f(void) {}\n", "integer from 0 to 65535" },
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
