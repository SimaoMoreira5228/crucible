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

test "what is not supported yet is reported, not compiled" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sources = [_][]const u8{
        "struct s { int x; } v;",
        "double f(void) { return 1.5; }",
        "int f(void) { return y; }",
        "int f(int x) { case 1: return x; }",
    };
    for (sources) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, 0);
        try std.testing.expect(result == .failed);
    }
}
