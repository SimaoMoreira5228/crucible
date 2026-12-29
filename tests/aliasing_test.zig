const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn classed(source: []const u8, class: []const u8, settings: crucible.Settings) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var options = settings;
    options.emit = .ir;
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "a.c", source, .{}, options);
    switch (result) {
        .object => |ir| return std.mem.count(u8, ir, class),
        .failed => |diagnostic| {
            std.debug.print("compile failed: {d}: {s}\n", .{ diagnostic.line, diagnostic.message });
            return error.TestUnexpectedResult;
        },
    }
}

test "accesses through pointers and members carry the class of their type" {
    const source =
        \\struct s { int a; double d; };
        \\void f(int *i, unsigned *u, struct s *p, short *h, int **pp) {
        \\    i[0] = 1; *u = 2; p->a = 3; p->d = 4; *h = 5; *pp = i;
        \\}
    ;
    try std.testing.expectEqual(3, try classed(source, "class @int32", .{}));
    try std.testing.expectEqual(1, try classed(source, "class @float64", .{}));
    try std.testing.expectEqual(1, try classed(source, "class @int16", .{}));
    try std.testing.expectEqual(1, try classed(source, "class @pointer", .{}));
    try std.testing.expectEqual(0, try classed(source, "class @", .{ .strict_aliasing = false }));
}

test "what may reach other types carries no class" {
    const cases = [_][]const u8{
        "void f(char *c, unsigned char *u, signed char *s) { *c = 1; *u = 2; *s = 3; }",
        "union u { int i; float f; }; int f(union u *p) { p->f = 1; return p->i; }",
        "union u { int i[2]; float f[2]; }; int f(union u *p) { p->f[1] = 1; return p->i[1]; }",
        "struct in { int i; }; union u { struct in a; float f; }; int f(union u *p) { p->f = 1; return p->a.i; }",
        "union u { struct { int i; } a[2]; float f; }; void f(union u *p) { p->a[1].i = 1; }",
        "typedef unsigned __attribute__((may_alias)) word; void f(void *p) { *(word *)p = 1; }",
        "struct __attribute__((may_alias)) w { int i; }; void f(struct w *p) { p->i = 1; }",
        "struct w { int i; } __attribute__((__may_alias__)); void f(struct w *p) { p->i = 1; }",
    };
    for (cases) |source| {
        try std.testing.expectEqual(0, try classed(source, "class @", .{}));
    }
}

test "a may_alias typedef stays the same type as the one it names" {
    const source =
        \\typedef unsigned __attribute__((__may_alias__, __aligned__(1))) word;
        \\unsigned *f(word *w) { unsigned *p = w; *w = 1; return p; }
    ;
    try std.testing.expectEqual(0, try classed(source, "class @int32", .{}));
}
