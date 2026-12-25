const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn compiles(source: []const u8) !void {
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, optimization);
        switch (result) {
            .object => |bytes| try std.testing.expectStringStartsWith(bytes, "\x7fELF"),
            .failed => |diagnostic| {
                std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "variables may be read where nothing has written them" {
    try compiles("int f(void) { int x; return x; }");
    try compiles("int f(int x) { switch (x) { case 1: break; case 2: x++; } return x; }");
    try compiles("int f(int x) { return x; x++; if (x) return x; while (x) x--; end: return x; }");
    try compiles("char *f(int x) { char *p; long n; while (x--) { p = p + n; } return p; }");
}

test "structs, unions and elided braces are accepted" {
    try compiles("struct s; struct s *p; struct s { struct s *next; union { int i; char c[4]; }; }; int f(void) { return p->next->i; }");
    try compiles("struct p { int a[2]; int b; } v = {1, 2, 3}; struct p f(struct p x) { struct p y = {0}; y = x; return y; }");
}

test "what is not supported yet is reported, not compiled" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sources = [_][]const u8{
        "struct s { int x : 3; } v;",
        "struct __attribute__((packed)) s { char c; int x; } v;",
        "#pragma pack(1)\nstruct s { char c; int x; } v;",
        "int x __attribute__((aligned(64)));",
        "struct s { int x; } v; int f(void) { return v.y; }",
        "double f(void) { return 1.5; }",
        "int f(void) { return y; }",
        "int f(int x) { case 1: return x; }",
    };
    for (sources) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, 0);
        try std.testing.expect(result == .failed);
    }
}
