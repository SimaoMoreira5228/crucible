const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn compiles(source: []const u8) !void {
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{ .optimization = optimization });
        switch (result) {
            .object => |bytes| try std.testing.expectStringStartsWith(bytes, "\x7fELF"),
            .failed => |diagnostic| {
                std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                return error.TestUnexpectedResult;
            },
        }
    }
}

fn fails(source: []const u8, expected: []const u8) !void {
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{ .optimization = optimization });
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, expected) != null);
            },
        }
    }
}

test "variables may be read on paths that never write them" {
    try compiles("int f(int x) { switch (x) { case 1: break; case 2: x++; } return x; }");
    try compiles("int f(int x) { return x; x++; if (x) return x; while (x) x--; end: return x; }");
    try compiles("int f(int x) { int y; if (x) y = 1; else y = 2; return y; }");
    try compiles("int f(void) { int x; return x; }");
    try compiles("int f(int x) { int y; if (x) y = 1; return y; }");
    try compiles("char *f(int x) { char *p; long n; while (x--) { p = p + n; } return p; }");
    try compiles("double f(int x) { double d; float g; if (x) { d = 1; g = 2; } return d + g; }");
    try compiles("int f(int x) { switch (x) { int y; case 1: y = 2; return y; default: return y; } }");
    try compiles("int f(int x) { if (x) goto skip; int y = 1; skip: return y; }");
}

test "internal visibility is accepted" {
    try compiles("__attribute__((visibility(\"internal\"))) int f(void) { return 1; }");
    try compiles("extern __attribute__((visibility(\"internal\"))) const int table[4]; int g(void) { return table[1]; }");
}

test "volatile accesses are preserved in lowered IR" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source =
        \\int read(volatile int *p) { return *p; }
        \\int local(void) { volatile int x = 1; x = x + 1; return x; }
        \\int array(void) { volatile int a[1] = {0}; a[0] = 1; return a[0]; }
    ;
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const ir = switch (result) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.count(u8, ir, "volatile") >= 8);
}

test "enum underlying types control layout and enumerator constants" {
    try compiles(
        "enum e : long { A = 1, B = 1L << 40 }; " ++
            "_Static_assert(sizeof(enum e) == 8, \"\"); " ++
            "_Static_assert(sizeof(A) == 8, \"\"); " ++
            "_Static_assert((enum e)-1 < 0, \"\"); " ++
            "int f(void) { return (int)(A + 1); }",
    );
    try compiles(
        "enum u : unsigned char { U = 200 }; " ++
            "_Static_assert(sizeof(enum u) == 1, \"\"); " ++
            "_Static_assert(sizeof(U) == 1, \"\"); " ++
            "_Static_assert(U == 200, \"\");",
    );
    try fails("enum e : unsigned char { X = 300 };", "not representable");
    try fails("enum e : float { X = 1 };", "integer type");
}

test "bit-precise integers are rejected instead of becoming int" {
    try fails("int f(void) { _BitInt(7) x = 1; return x; }", "bit-precise integers are not supported yet");
    try fails("unsigned _BitInt(64) value;", "bit-precise integers are not supported yet");
}

test "preprocessor diagnostics keep their text and warnings reach callers" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        "#warning \"be careful\"\nint f(void) { return 1; }\n",
        .{},
        .{ .warnings = &warnings },
    );
    switch (result) {
        .object => {},
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    try std.testing.expectEqualStrings("test.c", warnings.items[0].path);
    try std.testing.expectEqual(@as(u32, 1), warnings.items[0].line);
    try std.testing.expectEqualStrings("#warning \"be careful\"", warnings.items[0].message);
    try fails("#error \"bad thing\"\n", "#error \"bad thing\"");
}

test "structs, unions and elided braces are accepted" {
    try compiles("struct s; struct s *p; struct s { struct s *next; union { int i; char c[4]; }; }; int f(void) { return p->next->i; }");
    try compiles("struct p { int a[2]; int b; } v = {1, 2, 3}; struct p f(struct p x) { struct p y = {0}; y = x; return y; }");
}

test "floating point, bit fields, layout attributes and variadic functions are accepted" {
    try compiles("double g = 1.5 / 3; float f(float x, int n) { return x * n + (x != g) - -x; }");
    try compiles("struct __attribute__((packed)) s { char c; int x : 9; _Bool b : 1; } v = {1, 2, 1}; int f(void) { return v.x += v.b++; }");
    try compiles("typedef int word __attribute__((__mode__(__word__))); word w __attribute__((aligned(64))); extern int r(void) __asm__(\"\" \"renamed\"); int f(void) { return r() + sizeof(typeof(w)); }");
    try compiles("int f(int n, ...) { __builtin_va_list a; __builtin_va_start(a, n); int s = __builtin_va_arg(a, int); __builtin_va_end(a); return ({ s + n; }); }");
    try compiles("static inline int unused(void) { return 1; } int f(void) { return __func__[0]; }");
}

test "static addresses, computed goto, sizeof expressions and compound literals are accepted" {
    try compiles("static int f(void) { return 1; } struct { const char *n; int (*f)(void); } t[] = {{\"a\", f}, {\"b\", &f}}; int *p = &(int){3}; char *q = \"abc\" + 1; int x[] = {[3] = 1}; int *r = &x[2];");
    try compiles("extern const char id[]; const char *g(void) { return id; } const char id[] = {\"v\"};");
    try compiles("int f(int n) { static void *at[] = {&&one, &&two}; int r = 0; goto *at[n & 1]; one: r = 1; goto *at[1]; two: return r + sizeof(n + 1L) + sizeof((int[]){1, 2}) + _Generic(n, int: 1, default: 2); }");
}

test "generic selection preserves pointed-to qualifiers and enum identity" {
    try compiles(
        "enum alpha { A }; enum beta { B }; enum gamma; enum gamma *g; enum gamma { G }; " ++
            "const int *p; int * const q; " ++
            "_Static_assert(_Generic(p, const int *: 1, int *: 0), \"pointee qualifier\"); " ++
            "_Static_assert(_Generic(q, int *: 1, default: 0), \"top qualifier\"); " ++
            "_Static_assert(_Generic((enum alpha)0, enum beta: 0, enum alpha: 1), \"enum identity\"); " ++
            "_Static_assert(_Generic((enum gamma)0, enum gamma: 1), \"forward enum identity\");",
    );
}

test "static assertions are evaluated in declaration scopes" {
    try compiles("_Static_assert(1, \"file\"); struct s { _Static_assert(2, \"member\"); int x; }; int f(void) { _Static_assert(sizeof(int) == 4, \"block\"); return 0; }");
    try compiles("_Static_assert(1, \"adjacent \" \"strings\"); _Static_assert(1);");
    const sources = [_][]const u8{
        "_Static_assert(0, \"file\");",
        "struct s { _Static_assert(0, \"member\"); int x; };",
        "int f(void) { _Static_assert(0, \"block\"); return 0; }",
        "int x; _Static_assert(x, \"not constant\");",
        "_Static_assert(_Generic(1, int: 0, default: 1), \"generic\");",
        "_Static_assert(1, 42);",
        "const char *s = \"ok\"; _Static_assert(1, s);",
        "struct s { _Static_assert(1, 42); int x; };",
        "int f(void) { _Static_assert(1, 42); return 0; }",
        "static inline int f(void) { _Static_assert(1, 42); return 0; }",
        "_Static_assert(1, \"message\" + 1);",
    };
    for (sources) |source| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
    }
}

test "constant expressions bind names in short-circuited operands" {
    try compiles("_Static_assert(1 || (1 / 0), \"short circuit\");");
    try compiles("struct s { int a[2]; }; _Static_assert(1 || __builtin_offsetof(struct s, a[1]), \"member designator\");");
    try compiles("int f(void) { enum { value = 2 }; _Static_assert(1 ? 1 : value, \"local scope\"); return 0; }");
    try compiles("extern int value; _Static_assert(1 || sizeof(value), \"unevaluated type query\");");

    const invalid_sources = [_][]const u8{
        "_Static_assert(1 || missing, \"or\");",
        "_Static_assert(0 && missing, \"and\");",
        "_Static_assert(1 ? 1 : missing, \"conditional\");",
        "_Static_assert(0 ? missing : 1, \"conditional\");",
        "extern int value; _Static_assert(1 || value, \"not constant\");",
        "static inline int unused(int value) { _Static_assert(1 || value, \"not constant\"); return value; }",
        "struct s { int member; }; extern struct s object; _Static_assert(1 || object.member, \"not constant\");",
        "_Static_assert(1 || sizeof(missing), \"missing type operand\");",
        "int f(void) { _Static_assert(1 || missing, \"block\"); return 0; }",
        "static inline int f(void) { _Static_assert(1 || missing, \"deferred\"); return 0; }",
        "typedef int missing; _Static_assert(1 || missing, \"type name\");",
    };
    for (invalid_sources) |source| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
        try std.testing.expect(result.failed.message.len != 0);
    }
}

test "deferred inline functions validate scopes without emitting a body" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const invalid_sources = [_][]const u8{
        "static inline int unused(void) { _Static_assert(1 - 1, \"failure\"); return 0; }",
        "static inline int unused(int x) { _Static_assert(sizeof(x) == 1, \"parameter\"); return 0; }",
        "static inline int unused(void) { enum { n = 0 }; _Static_assert(n, \"local enum\"); return 0; }",
        "static inline int unused(void) { const int x = 0; x = 1; return x; }",
        "static inline int unused(void) { return undeclared_name; }",
        "static inline int unused(void) { return later; } int later;",
        "static inline int unused(void) { return __builtin_no_such_thing(); }",
    };
    for (invalid_sources) |source| {
        const invalid = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(invalid == .failed);
    }
    const valid = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        "typedef int number; static inline int unused(number x) { enum { n = 2 }; _Static_assert(sizeof(x) == sizeof(number) && n == 2, \"valid\"); return x; } int f(void) { return 1; }",
        .{},
        .{ .emit = .ir },
    );
    try std.testing.expect(valid == .object);
    try std.testing.expect(std.mem.indexOf(u8, valid.object, "@unused") == null);
    try compiles("static inline int inner(int x) { return x + 1; } static inline int outer(int x) { return inner(x); } int f(void) { return outer(2); }");
}

test "const-qualified objects may be initialized but not modified" {
    try compiles("int f(void) { const int value = 1; return value; }");
    try compiles("int f(void) { const int values[2] = {1, 2}; return values[0]; }");
    try compiles("struct s { int values[2]; }; int f(void) { const struct s value = {{1, 2}}; return value.values[0]; }");
    try compiles("struct s { const int *pointer; int value; }; void f(struct s *a, struct s *b) { *a = *b; }");
    try compiles("struct s { const int value; }; int f(void) { struct s a = {1}; return a.value; }");
}

test "referenced weak functions and objects remain undefined weak symbols" {
    try compiles("extern int optional_data __attribute__((weak)); int read_optional(void) { return optional_data; }");
    try compiles("extern int optional_call(void) __attribute__((weak)); int call_optional(void) { return optional_call ? optional_call() : 0; }");
}

test "gcc extensions that system headers and SQLite use are accepted" {
    try compiles("typedef __signed__ __int128 s128 __attribute__((aligned(16))); struct s { s128 v; }; int f(void) { return sizeof(struct s); }");
    try compiles("typedef struct { void *p[4]; } buf __attribute__((__aligned__)); buf b; int f(void) { buf c = b; return sizeof c; }");
    try compiles("long f(long *p, long v) { __sync_synchronize(); __atomic_store_n(p, v, __ATOMIC_RELEASE); long r; if (__builtin_add_overflow(v, 1, &r)) return 0; return r + __atomic_load_n(p, 2) + __builtin_clzll(v) + __builtin_ctz(v) + __builtin_bswap32(v); }");
    try compiles("int f(int n) { switch (n) { int a[2]; case 0: a[0] = 1; return a[0]; case 1: a[1] = 2; return a[1]; } if (n) goto in; { int b[3]; in: b[0] = n; return b[0]; } }");
}

test "old style C, gcc builtins and odd widths are accepted" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const early = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        "int add(a, b) char a; float b; { return a + b; } main() { return add(1, 2) + later(3); } later(int x) { abs(x); return x; }",
        .{},
        .{ .c89 = true },
    );
    try std.testing.expect(early == .object);
    try fails("int f(void) { return later(3); }", "implicit declaration of function 'later'");

    try compiles("#define N 2\n#pragma push_macro(\"N\")\n#undef N\n#pragma pop_macro(\"N\")\nint a[N == 2 ? 1 : -1];");
    try compiles("struct s { unsigned long long v : 40; } x; unsigned long long f(void) { return x.v << 32; }");
    try compiles("struct s { int n; int v[]; } a = {3, {1, 2, 3}}; struct t { char c; char d[]; } e = {1, \"abc\"};");
    try compiles("struct { struct { int a, b; } in[2]; } v = { .in[1].b = 7 }; unsigned long u = (unsigned int)-4;");
    try compiles("int c = __builtin_choose_expr(__builtin_types_compatible_p(int[2], int[]), 3, 4); int f(int x) { return __builtin_ffs(x); }");
    try compiles("void g(long a, long b, long c, long d, long e, long f, long h, ...) { } void f(void) { g(1, 2, 3, 4, 5, 6, 7, 8); }");
}

test "packing pragmas change the layout" {
    try compiles("#pragma pack(push, 1)\nstruct a { char c; int x; };\n#pragma pack(pop)\nstruct b { char c; int x; };\nint a[sizeof(struct a) == 5 ? 1 : -1]; int b[sizeof(struct b) == 8 ? 1 : -1];");
}

test "variable length arrays are sized where they are declared" {
    try compiles("int f(int n) { int a[n], g[n][n + 1]; typedef int row[n]; row r; g[0][0] = a[0] = r[0] = 1; return sizeof a + sizeof g[0] + sizeof(int[n * 2]) + (&g[1] - g); }");
    try compiles("int f(int n) { int s = 0; while (n--) { char b[n + 1]; b[n] = 1; if (n == 3) continue; if (n == 1) break; s += b[n]; } switch (s) { case 0: { int q[s + 1]; q[0] = 1; s = q[0]; break; } } return s; }");
    try compiles("void g(int n, int a[n]); void f(int n) { int a[n]; g(n, a); }");
}

test "a function declared only inline makes no symbol" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        "inline int unused(int x) { return x; }",
        .{},
        .{ .emit = .ir },
    );
    try std.testing.expect(result == .object);
    try std.testing.expect(std.mem.indexOf(u8, result.object, "@unused") == null);
}

test "linkage pragmas reach the symbols they name" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const source =
        \\#pragma weak late
        \\#pragma GCC visibility push(hidden)
        \\int inside(void) { return 1; }
        \\#pragma GCC visibility pop
        \\int outside(void) { return 2; }
        \\int late(void) { return 3; }
    ;
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{ .emit = .ir });
    try std.testing.expect(result == .object);

    var lines = std.mem.splitScalar(u8, result.object, '\n');
    var checked: u32 = 0;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "@inside") != null) {
            try std.testing.expect(std.mem.indexOf(u8, line, "hidden") != null);
            checked += 1;
        } else if (std.mem.indexOf(u8, line, "@outside") != null) {
            try std.testing.expect(std.mem.indexOf(u8, line, "hidden") == null);
            checked += 1;
        } else if (std.mem.indexOf(u8, line, "@late") != null) {
            try std.testing.expect(std.mem.indexOf(u8, line, "weak") != null);
            checked += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 3), checked);

    try fails("#pragma weak a = b\nint b(void) { return 0; }", "unsupported #pragma weak");
}

test "forward gotos restore exited variable length array scopes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "test.c",
        "int f(int n) { { int values[n]; if (n) goto done; values[0] = 1; } done: return n; }",
        .{},
        .{ .emit = .ir },
    );
    try std.testing.expect(result == .object);
    try std.testing.expect(std.mem.count(u8, result.object, "stack_restore ") >= 2);
}

test "gotos cannot enter a variable length array scope" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const invalid_sources = [_][]const u8{
        "int f(int n) { goto inside; int values[n]; inside: return n; }",
        "int f(int n) { int values[n]; goto sibling; { int other[n]; sibling: return n; } }",
        "int f(int n) { int values[n]; void *target = &&inside; goto *target; inside: return n; }",
    };
    for (invalid_sources) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.indexOf(u8, result.failed.message, "variable length array") != null);
    }
}

// NOTE: the loop leaves a trivial block parameter behind, and its blocks are built out of dominance order.
test "128 bit integers live through loops and branches" {
    try compiles("extern float f; int main(void) { __int128 i = f; if (i <= 10) do { ++i; } while (i != 11); return 0; }");
    try compiles("__int128 f(__int128 x, unsigned n) { __int128 r = 1; for (; n; n--) { r *= x; x *= x; } return r; }");
}

test "preprocessed output keeps tokens apart and keeps pragmas" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source = "#define NEG -1\n#pragma pack(1)\nint x = -NEG;\n";
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "t.c", source, .{}, .{ .emit = .preprocessed });
    const text = result.object;
    try std.testing.expect(std.mem.find(u8, text, "#pragma pack ( 1 )") != null);
    try std.testing.expect(std.mem.find(u8, text, "- -1") != null);
}

test "debug information gives the object a line table" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source = "int f(int x) {\n  for (int i = 0; i < x; i++)\n    x--;\n  return x;\n}\n";
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "t.c", source, .{}, .{ .debug = true });
    try std.testing.expect(std.mem.find(u8, result.object, ".debug_line") != null);
}

test "atomics, thread locals, weak definitions and newer C are accepted" {
    try compiles("_Atomic int a; _Atomic(long) b; int f(void) { a += 2; a *= 3; b++; return a-- + __atomic_load_n(&a, 5); }");
    try compiles("static _Thread_local int t; extern __thread long u; __attribute__((weak)) int w(void) { return t + (int)u; }");
    try compiles("int f(int x) { switch (x) { case 1 ... 9: return 1; default: return 0; } } constexpr int n = 3; int a[n]; _Alignas(64) char c;");
    try compiles("int f(void) { __auto_type x = 1.5; auto y = &x; return (int)*y; }");
    try compiles("unsigned short u[] = u\"ab\"; int w[] = L\"cd\"; int q = U'e' + L'f'; int n[sizeof u == 6 && sizeof w == 12 ? 1 : -1];");
}

test "atomic load, store and compare-exchange orders are validated" {
    const valid = "int f(void) { int value = 0; int expected = 0; " ++
        "__atomic_compare_exchange_n(&value, &expected, 1, 0, 5, 0); " ++
        "return __atomic_load_n(&value, 2); }";
    try compiles(valid);

    var ir_arena: std.heap.ArenaAllocator = .init(gpa);
    defer ir_arena.deinit();
    const ir_result = try crucible.compile(
        gpa,
        ir_arena.allocator(),
        std.testing.io,
        "test.c",
        valid,
        .{},
        .{ .emit = .ir },
    );
    try std.testing.expect(ir_result == .object);
    try std.testing.expect(std.mem.indexOf(u8, ir_result.object, "failure relaxed") != null);

    const invalid_sources = [_][]const u8{
        "int f(void) { int value; return __atomic_load_n(&value, 3); }",
        "int f(void) { int value; return __atomic_load_n(&value, 4); }",
        "int f(void) { int value; __atomic_store_n(&value, 1, 2); return 0; }",
        "int f(void) { int value; __atomic_store_n(&value, 1, 4); return 0; }",
        "int f(void) { int value = 0, expected = 0; __atomic_compare_exchange_n(&value, &expected, 1, 0, 5, 3); return 0; }",
        "int f(void) { int value = 0, expected = 0; __atomic_compare_exchange_n(&value, &expected, 1, 0, 4, 5); return 0; }",
        "int f(void) { int value = 0, expected = 0; __atomic_compare_exchange_n(&value, &expected, 1, 0, 3, 2); return 0; }",
    };

    for (invalid_sources) |source| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.indexOf(u8, result.failed.message, "memory order") != null);
    }
}

test "atomic pointer fetch arithmetic counts bytes" {
    try compiles(
        "int *f(int **p, long n) { int *old = __atomic_fetch_add(p, n, 5); " ++
            "__atomic_fetch_sub(p, 8, 5); return __atomic_add_fetch(p, 4, 5) + (old != 0); }",
    );
    try compiles("struct s { char bytes[16]; }; struct s *f(struct s **p) { return __sync_fetch_and_add(p, -16); }");

    var ir_arena: std.heap.ArenaAllocator = .init(gpa);
    defer ir_arena.deinit();
    const ir_result = try crucible.compile(
        gpa,
        ir_arena.allocator(),
        std.testing.io,
        "test.c",
        "struct s { char bytes[16]; }; struct s *f(struct s **p) { return __atomic_add_fetch(p, 4, 5); }",
        .{},
        .{ .emit = .ir },
    );
    try std.testing.expect(ir_result == .object);
    try std.testing.expect(std.mem.indexOf(u8, ir_result.object, "atomic.rmw.add.i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_result.object, "const.i64 64") == null);

    const invalid_sources = [_]struct { source: []const u8, message: []const u8 }{
        .{
            .source = "int *f(int **p) { return __atomic_fetch_and(p, 1, 5); }",
            .message = "atomic pointer operation",
        },
        .{
            .source = "int *f(int **p) { return __atomic_fetch_add(p, p, 5); }",
            .message = "atomic pointer offset",
        },
    };
    for (invalid_sources) |invalid| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", invalid.source, .{}, .{});
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.indexOf(u8, result.failed.message, invalid.message) != null);
    }
}

test "what git needs is accepted" {
    try compiles("typedef union { int *a; long *b; } either __attribute__((__transparent_union__)); void g(either); void f(long *p) { g(p); }");
    try compiles("struct s { void (*a)(void); void (*b)(void); }; void x(void); struct s v = { .b = x, .a = x }; struct s w[] = { [0].a = x, [0] = { x, 0 } };");
    try compiles("int f(int x, int y) { __asm__(\"\" : \"+r\"(x), \"+r\"(y)); __asm__ __volatile__(\"\" : \"=r\"(x) : \"0\"(y) : \"memory\"); return x; }");
    try compiles("void g(void *); void f(unsigned n) { g(__builtin_alloca(n)); g(__builtin_alloca(16)); }");
}

test "inline assembly the backend cannot take is named where it is written" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "int f(int x) {\n__asm__(\"pdep %0, %0, %0\" : \"+r\"(x));\nreturn x; }", .message = "instruction \"pdep %0, %0, %0\"" },
        .{ .source = "int f(int x) {\n__asm__(\"nop\" : \"+x\"(x));\nreturn x; }", .message = "constraint \"=x\"" },
        .{ .source = "void f(void) {\n__asm__(\"nop\" ::: \"xmm0\"); }", .message = "clobber \"xmm0\"" },
        .{ .source = "void f(double d) {\n__asm__(\"nop\" :: \"x\"(d)); }", .message = "integers or pointers" },
    };
    for (cases) |case| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", case.source, .{}, .{});
        try std.testing.expect(result == .failed);
        try std.testing.expectEqual(@as(u32, 2), result.failed.line);
        try std.testing.expect(std.mem.indexOf(u8, result.failed.message, case.message) != null);
    }
}

test "va_arg of a promoted type or an empty struct compiles" {
    try compiles("void f(int n, ...) { __builtin_va_list a; __builtin_va_start(a, n); float x = __builtin_va_arg(a, float); char c = __builtin_va_arg(a, char); }");
    try compiles("typedef struct {} none; void f(int n, ...) { __builtin_va_list a; __builtin_va_start(a, n); none e = __builtin_va_arg(a, none); }");
}

test "true and false name things where a declaration says so" {
    try compiles("typedef enum { false, true } truth; truth t = true;");
    try compiles("int false(void) { return 0; } int f(void) { int true = false(); return true; }");
    try compiles("__complex double *p; int n = sizeof(__complex float);");
}

test "an attribute argument that needs types from the program is refused, not guessed" {
    const source = "typedef long T; typedef int v __attribute__((vector_size(2 * sizeof(T)))); v x;";
    try fails(source, "this attribute is not supported yet");
}

test "what complex arithmetic does not cover yet is refused" {
    try compiles("double _Complex cabs_like(double _Complex); float _Complex *p; int n = sizeof(double _Complex);");
    const wide = "_Complex long double is not supported yet";
    try fails("int f(void) { long double _Complex z; z = 2; return 0; }", wide);
    try fails("long double _Complex g(void); void f(void) { g(); }", wide);
    try fails("struct s { long double _Complex parts[2]; };", wide);
    try fails("long double _Complex z = 1.0;", wide);
}

test "what is not supported yet is reported, not compiled" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sources = [_][]const u8{
        "__float128 f(__float128 x) { return x; }",
        "int f(void) { const int value = 1; value = 2; return value; }",
        "int f(const int *value) { *value = 1; return 0; }",
        "struct s { int value; }; int f(void) { const struct s value = {0}; value.value = 1; return value.value; }",
        "struct s { int values[2]; }; int f(void) { const struct s value = {{0}}; value.values[0] = 1; return value.values[0]; }",
        "struct s { const int value; }; void f(struct s *a, struct s *b) { *a = *b; }",
        "struct i { const int value; }; struct o { struct i values[2]; }; void f(struct o *a, struct o *b) { *a = *b; }",
        "union u { int value; const int fixed; }; void f(union u *a, union u *b) { *a = *b; }",
        "struct s { int *const pointer; }; void f(struct s *a, struct s *b) { *a = *b; }",
        "int * _Atomic p;",
        "int f(void); int f(int n) { return n; }",
        "int f(int x) { __asm__(\"pdep %0, %0, %0\" : \"+r\"(x)); return x; }",
        "void g(void *); void f(int n) { while (n--) g(__builtin_alloca(8)); }",
        "struct s { int x; } v; int f(void) { return v.y; }",
        "int f(void) { return y; }",
        "int f(int x) { case 1: return x; }",
    };
    for (sources) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
    }
}

test "capsule verification compares reused and clean compilation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "verify.h", .data = "#define VALUE 7\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{
        .directories = &directories,
        .preprocessor_cache = &cache,
    };
    const source = "#include <verify.h>\nVALUE\n";

    var warm_arena: std.heap.ArenaAllocator = .init(gpa);
    defer warm_arena.deinit();
    const warm = try crucible.compile(
        gpa,
        warm_arena.allocator(),
        std.testing.io,
        "main.c",
        source,
        options,
        .{ .emit = .preprocessed },
    );
    try std.testing.expect(warm == .object);
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 0, .misses = 1, .entries = 1 }, cache.stats());

    var warnings: std.ArrayList(crucible.Warning) = .empty;
    var includes: std.ArrayList([]const u8) = .empty;
    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "main.c",
        source,
        options,
        .{
            .emit = .preprocessed,
            .warnings = &warnings,
            .includes = &includes,
            .verify_capsules = true,
        },
    );
    const verified_text = switch (verified) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    try std.testing.expectEqual(@as(usize, 1), includes.items.len);
    try std.testing.expect(std.mem.endsWith(u8, includes.items[0], "verify.h"));

    var clean_options = options;
    clean_options.cache = null;
    clean_options.preprocessor_cache = null;
    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "main.c",
        source,
        clean_options,
        .{ .emit = .preprocessed },
    );
    const clean_text = switch (clean) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings(clean_text, verified_text);
}

test "capsule verification reports mismatched replay output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "int value;\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wrong.h", .data = header });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const header_path = try std.fs.path.join(path_arena.allocator(), &.{ root, "wrong.h" });

    var id: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(header, &id, .{});
    var cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer cache.deinit();
    const events = [_]crucible.CapsuleEvent{.{
        .emit_token = .{
            .kind = crucible.token.Kind.identifier,
            .punctuator = crucible.token.Punctuator.none,
            .flags = .{},
            .text = "wrong",
            .line = 1,
            .file = header_path,
        },
    }};
    try cache.store(id, header_path, &events);

    const directories = [_][]const u8{root};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "main.c",
        "#include <wrong.h>\n",
        .{ .directories = &directories, .preprocessor_cache = &cache },
        .{ .emit = .preprocessed, .verify_capsules = true },
    );
    switch (result) {
        .object => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "capsule verification mismatch") != null);
        },
    }
    try std.testing.expectEqual(crucible.CapsuleCache.Stats{ .hits = 1, .misses = 1, .entries = 1 }, cache.stats());
}

test "JIT compilation exposes native code and diagnostics" {
    const source =
        \\int answer(void) { return 42; }
        \\int add(int a, int b) { return a + b; }
    ;
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var warnings: std.ArrayList(crucible.Warning) = .empty;
        const result = try crucible.compileJit(
            gpa,
            arena.allocator(),
            std.testing.io,
            "jit.c",
            source,
            .{},
            .{ .optimization = optimization, .warnings = &warnings },
        );
        const jit = switch (result) {
            .jit => |handle| handle,
            .failed => return error.TestUnexpectedResult,
        };
        defer jit.deinit();
        try std.testing.expectEqual(@as(usize, 0), warnings.items.len);

        const answer_address = jit.lookup("answer") orelse return error.TestUnexpectedResult;
        const answer: *const fn () callconv(.c) i32 = @ptrCast(@alignCast(answer_address));
        try std.testing.expectEqual(@as(i32, 42), answer());

        const add_address = jit.lookup("add") orelse return error.TestUnexpectedResult;
        const add: *const fn (i32, i32) callconv(.c) i32 = @ptrCast(@alignCast(add_address));
        try std.testing.expectEqual(@as(i32, 42), add(20, 22));
        try std.testing.expectEqual(@as(i32, 0), add(-10, 10));
        try std.testing.expect(jit.lookup("missing") == null);
    }

    var failed_arena: std.heap.ArenaAllocator = .init(gpa);
    defer failed_arena.deinit();
    const failed = try crucible.compileJit(
        gpa,
        failed_arena.allocator(),
        std.testing.io,
        "bad_jit.c",
        "int bad(void) { return missing; }\n",
        .{},
        .{},
    );
    switch (failed) {
        .jit => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "missing is not declared") != null);
        },
    }

    var warned_arena: std.heap.ArenaAllocator = .init(gpa);
    defer warned_arena.deinit();
    var warned: std.ArrayList(crucible.Warning) = .empty;
    const warned_result = try crucible.compileJit(
        gpa,
        warned_arena.allocator(),
        std.testing.io,
        "warn_jit.c",
        "#warning \"jit warning\"\nint answer(void) { return 1; }\n",
        .{},
        .{ .warnings = &warned },
    );
    const warned_jit = switch (warned_result) {
        .jit => |handle| handle,
        .failed => return error.TestUnexpectedResult,
    };
    defer warned_jit.deinit();
    try std.testing.expectEqual(@as(usize, 1), warned.items.len);
    try std.testing.expect(std.mem.indexOf(u8, warned.items[0].message, "#warning") != null);
}

test "-fwrapv stops signed arithmetic from being marked as non-wrapping" {
    const source = "int next(int a) { return a + 1; }";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var found: [2]bool = undefined;
    for ([_]bool{ false, true }, &found) |wrap_signed, *nsw| {
        const result = try crucible.compile(
            std.testing.allocator,
            arena.allocator(),
            std.testing.io,
            "wrap.c",
            source,
            .{},
            .{ .emit = .ir, .wrap_signed = wrap_signed },
        );
        const ir = switch (result) {
            .object => |bytes| bytes,
            .failed => return error.TestUnexpectedResult,
        };
        nsw.* = std.mem.indexOf(u8, ir, "nsw") != null;
    }
    try std.testing.expectEqualSlices(bool, &.{ true, false }, &found);
}

test "__builtin_frame_address of the current frame compiles and others are refused" {
    try compiles("unsigned long top(void) { return (unsigned long)__builtin_frame_address(0); }");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try crucible.compile(
        std.testing.allocator,
        arena.allocator(),
        std.testing.io,
        "frame.c",
        "void *up(void) { return __builtin_frame_address(1); }",
        .{},
        .{},
    );
    try std.testing.expect(result == .failed);
}

test "carry-less multiply builtins and array range designators compile" {
    try compiles(
        \\typedef long long v2di __attribute__((__vector_size__(16)));
        \\v2di f(v2di a, v2di b) { return __builtin_ia32_pclmulqdq128(a, b, 0x10); }
    );
    try compiles("static const int table[8] = { [0 ... 7] = 3, [2] = 5 }; int g(int i) { return table[i]; }");
}
