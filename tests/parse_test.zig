const std = @import("std");
const crucible = @import("crucible");

const Tag = crucible.ast.Tag;

const gpa = std.testing.allocator;

const Parsed = struct {
    tree: crucible.ast.Ast,
    tokens: []const crucible.Token,
};

fn parse(arena: std.mem.Allocator, pp: *crucible.Preprocessor, source: []const u8) !Parsed {
    try pp.start("test.c", source);
    var tokens: std.ArrayList(crucible.Token) = .empty;
    while (true) {
        const token = try pp.next();
        if (token.kind == .end) break;
        try tokens.append(arena, token);
    }
    var parser = try crucible.Parser.init(gpa, arena, &pp.identifiers, tokens.items);
    return .{ .tree = try parser.parse(), .tokens = tokens.items };
}

fn render(arena: std.mem.Allocator, parsed: Parsed, index: u32, out: *std.ArrayList(u8)) !void {
    const node = parsed.tree.nodes.get(index);
    var children: std.ArrayList(u32) = .empty;
    var each = parsed.tree.children(index);
    while (each.next()) |child| try children.append(arena, child);

    if (children.items.len == 0) return out.appendSlice(arena, parsed.tokens[node.token].text);
    try out.append(arena, '(');
    try out.appendSlice(arena, @tagName(node.tag));
    var at = children.items.len;
    while (at > 0) : (at -= 1) {
        try out.append(arena, ' ');
        try render(arena, parsed, children.items[at - 1], out);
    }
    try out.append(arena, ')');
}

fn expectTree(source: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{});
    defer pp.deinit();
    const parsed = try parse(arena.allocator(), &pp, source);
    var out: std.ArrayList(u8) = .empty;
    try render(arena.allocator(), parsed, parsed.tree.root(), &out);
    try std.testing.expectEqualStrings(expected, out.items);
}

fn expectFailure(source: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{});
    defer pp.deinit();
    try std.testing.expectError(error.ParseFailed, parse(arena.allocator(), &pp, source));
}

test "operators group by precedence and assignment groups to the right" {
    try expectTree(
        "int x = a = b + c * d - e;",
        "(translation_unit (declaration int (init_declarator (declarator x)" ++
            " (assign a (binary (binary b (binary c d)) e)))))",
    );
}

test "a typedef name decides between a declaration and a product, until shadowed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{});
    defer pp.deinit();
    const parsed = try parse(arena.allocator(), &pp,
        \\typedef int T; void f(void) { T * a; { int T; T * a; } T b; }
    );
    const tags = parsed.tree.nodes.items(.tag);
    try std.testing.expectEqual(2, std.mem.count(Tag, tags, &.{.typedef_name}));
    try std.testing.expectEqual(1, std.mem.count(Tag, tags, &.{.expression_statement}));
}

test "declarators and the GNU forms headers use" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pp = try crucible.Preprocessor.init(gpa, arena.allocator(), std.testing.io, .{});
    defer pp.deinit();
    _ = try parse(arena.allocator(), &pp,
        \\typedef __builtin_va_list va;
        \\int (*signal(int, void (*)(int)))(int);
        \\extern int printf(const char *__restrict, ...) __asm__("p") __attribute__((nonnull(1)));
        \\struct s { unsigned a : 3, : 0; union { int b; float c[]; }; } __attribute__((packed));
        \\enum e : long { A, B = A << 2, };
        \\int old(a, b) int a; char *b; { return a; }
        \\int main(int argc, char **argv) {
        \\  struct s v = {.a = 1, .b = 2}; int m[] = {[0 ... 3] = 1, [5] = 2};
        \\  for (int i = 0; i < argc; ++i) if (i) continue; else break;
        \\  switch (argc) { case 1 ... 3: default: ; }
        \\  int n = ({ int t = sizeof(struct s); t; }) + __builtin_offsetof(struct s, a);
        \\  void *p = &&end; goto *p; asm volatile ("" ::: "memory");
        \\  n = __extension__ (int){ 1 };
        \\  n = _Generic(n, int: (struct s){0}.a, default: (long)-n ?: 2);
        \\end:
        \\}
    );
}

test "malformed input is rejected, however deeply it nests" {
    try expectFailure("int x = ;");
    try expectFailure("void f(void) { if x; }");
    try expectFailure("int x y;");
    try expectFailure("void f(void) {");
    const opening: [100000]u8 = @splat('(');
    try expectFailure("int x = " ++ opening ++ "1;");
}
