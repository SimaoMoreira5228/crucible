const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

// NOTE: each pair of operand types is tried on the ends of their ranges, into every kind of result type.
const overflow =
    \\int printf(const char *format, ...);
    \\typedef unsigned __int128 u128;
    \\typedef __int128 i128;
    \\static unsigned long long hash;
    \\static void mix(u128 result, int flag) {
    \\    hash = (hash ^ (unsigned long long)result) * 0x100000001b3ull;
    \\    hash = (hash ^ (unsigned long long)(result >> 64)) * 0x100000001b3ull;
    \\    hash = (hash ^ (unsigned long long)flag) * 0x100000001b3ull;
    \\}
    \\static volatile u128 edges[12];
    \\#define INTO(R, x, y) do { R r; int f; \
    \\    f = __builtin_add_overflow(x, y, &r); mix(r, f); \
    \\    f = __builtin_sub_overflow(x, y, &r); mix(r, f); \
    \\    f = __builtin_mul_overflow(x, y, &r); mix(r, f); } while (0)
    \\#define PAIR(name, A, B) static void name(void) { \
    \\    hash = 0; \
    \\    for (int i = 0; i < 12; i++) for (int j = 0; j < 12; j++) { \
    \\        A x = (A)edges[i]; B y = (B)edges[j]; \
    \\        INTO(signed char, x, y); INTO(unsigned short, x, y); INTO(int, x, y); INTO(unsigned, x, y); \
    \\        INTO(long, x, y); INTO(unsigned long, x, y); INTO(i128, x, y); INTO(u128, x, y); \
    \\        INTO(int, x, 1); INTO(unsigned, -7, y); \
    \\    } \
    \\    printf(#name " %llx\n", hash); }
    \\PAIR(bytes, signed char, unsigned char)
    \\PAIR(flags, _Bool, int)
    \\PAIR(ints, int, int)
    \\PAIR(mixed, int, unsigned)
    \\PAIR(unsigneds, unsigned, unsigned)
    \\PAIR(longs, long, long)
    \\PAIR(wide, unsigned long, long)
    \\PAIR(huge, unsigned long, unsigned long)
    \\PAIR(narrow, short, unsigned long)
    \\PAIR(quads, i128, i128)
    \\PAIR(crossed, i128, u128)
    \\PAIR(unsigned_quads, u128, u128)
    \\#define TYPED(R, add, sub, mul) do { R r; int f; \
    \\    f = __builtin_##add##_overflow(edges[i], edges[j], &r); mix(r, f); \
    \\    f = __builtin_##sub##_overflow(edges[i], edges[j], &r); mix(r, f); \
    \\    f = __builtin_##mul##_overflow(edges[i], edges[j], &r); mix(r, f); } while (0)
    \\static void typed(void) {
    \\    hash = 0;
    \\    for (int i = 0; i < 12; i++) for (int j = 0; j < 12; j++) {
    \\        TYPED(int, sadd, ssub, smul);
    \\        TYPED(long, saddl, ssubl, smull);
    \\        TYPED(long long, saddll, ssubll, smulll);
    \\        TYPED(unsigned, uadd, usub, umul);
    \\        TYPED(unsigned long, uaddl, usubl, umull);
    \\        TYPED(unsigned long long, uaddll, usubll, umulll);
    \\    }
    \\    printf("typed %llx\n", hash);
    \\}
    \\int main(void) {
    \\    u128 one = 1;
    \\    u128 values[12] = { 0, 1, 2, -one, -(one << 31), (one << 31) - 1, -(one << 63), (one << 63) - 1,
    \\        (one << 64) - 1, one << 127, (one << 127) - 1, 46341 };
    \\    for (int i = 0; i < 12; i++) edges[i] = values[i];
    \\    bytes(); flags(); ints(); mixed(); unsigneds(); longs(); wide(); huge(); narrow();
    \\    quads(); crossed(); unsigned_quads(); typed();
    \\    return 0;
    \\}
    \\
;

const initializers =
    \\int printf(const char *format, ...);
    \\struct In { int a, b; };
    \\struct Out { struct In in; int c; };
    \\struct Deep { struct Out out; int d; };
    \\struct Named { const char *name; int n; };
    \\struct Pointers { struct { int *p; int (*f)(void); } in; int n; };
    \\static int target = 5;
    \\static int one(void) { return 1; }
    \\static struct Named named[] = { "a", 1, &"bc"[0], 2 };
    \\static struct Pointers pointers = { &target, one, 3 };
    \\static struct Out literal = { (struct In){ 1, 2 }, 3 };
    \\static struct Out elided = { 1, 2, 3 };
    \\static struct Deep designated = { .out = 1, 2, 3, 4 };
    \\static int size = sizeof((struct In){ 1, 2 });
    \\struct In make(void) { return (struct In){ 8, 9 }; }
    \\static int length = sizeof(make());
    \\static void show(struct Out o) { printf("%d %d %d\n", o.in.a, o.in.b, o.c); }
    \\int main(void) {
    \\    int p = 10, q = 11, r = 12, s = 13;
    \\    const struct In in = { 20, 21 };
    \\    struct In *to = &(struct In){ 30, 31 };
    \\    struct Out locals[] = {
    \\        p, q, r, in, r, *to, 1, make(), 2, p + 1, q, r, p ? in : *to, 7, (p, make()), 8, (long)p, 1, 2,
    \\        (struct In){ 4, 5 }, 6,
    \\    };
    \\    for (unsigned i = 0; i < sizeof locals / sizeof *locals; i++) show(locals[i]);
    \\    struct Deep a = { .out = p, q, r, s }, b = { .out = p, .d = s };
    \\    struct Out indexed[] = { [1] = p, q, r, [0] = s };
    \\    show(a.out); show(b.out); show(indexed[0]); show(indexed[1]);
    \\    show(literal); show(elided); show(designated.out);
    \\    printf("%d %d %d\n", a.d, b.d, designated.d);
    \\    printf("%s%d %s%d\n", named[0].name, named[0].n, named[1].name, named[1].n);
    \\    printf("%d %d %d %d %d\n", *pointers.in.p, pointers.in.f(), pointers.n, size, length);
    \\    return 0;
    \\}
    \\
;

const universal_names =
    \\int printf(const char *format, ...);
    \\#define caf\u00e9 7
    \\#ifndef café
    \\#error one macro has two names
    \\#endif
    \\#define JOIN(a, b) a##b
    \\struct s { int \u00fc; int \U0001F600; };
    \\int \u03c0 = 3;
    \\int na\u00efve(int \u00e9t\u00e9) { return été + 1; }
    \\int main(void) {
    \\    struct s v = { 1, 2 };
    \\    int JOIN(x\u00e9, y) = 4;
    \\    goto f\u00edn;
    \\fín:
    \\    printf("%d %d %d %d %d\n", π, naïve(café), v.ü, v.😀, xéy);
    \\    return 0;
    \\}
    \\
;

const classification =
    \\int printf(const char *format, ...);
    \\#define SHOW(T, v) do { volatile T x = (v); \
    \\    printf("%d%d%d%d%d%d %d%d%d%d%d%d %d\n", !!__builtin_isnan(x), __builtin_isinf_sign(x), \
    \\        !!__builtin_isinf(x), !!__builtin_isfinite(x), !!__builtin_isnormal(x), !!__builtin_signbit(x), \
    \\        __builtin_isgreater(x, 0), __builtin_isgreaterequal(x, 0), __builtin_isless(x, 0), \
    \\        __builtin_islessequal(x, 0), __builtin_islessgreater(x, 0), __builtin_isunordered(x, 0), \
    \\        __builtin_fpclassify(1, 2, 3, 4, 5, x)); } while (0)
    \\#define ALL(T, smallest) do { \
    \\    SHOW(T, 0); SHOW(T, -(T)0.0); SHOW(T, -2); SHOW(T, smallest); SHOW(T, (smallest) / 4); \
    \\    SHOW(T, __builtin_inf()); SHOW(T, -__builtin_inf()); \
    \\    SHOW(T, __builtin_nan("")); SHOW(T, -__builtin_nan("")); } while (0)
    \\int (next)(int (x)) { return x + 1; }
    \\int (*(chosen)(void))(int) { return next; }
    \\int main(void) {
    \\    ALL(float, 0x1p-126f);
    \\    ALL(double, 0x1p-1022);
    \\    ALL(long double, 0x1p-16382L);
    \\    printf("%d\n", chosen()(2));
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

// NOTE: compiles and runs the program, and expects the output the system compiler's build gives.
fn behavesAsSystem(program: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "program.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    for ([_]u8{ 0, 2 }) |level| {
        const result = try crucible.compile(
            gpa,
            arena,
            std.testing.io,
            "program.c",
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
        const object_path = try std.fmt.allocPrint(arena, "{s}/program{d}.o", .{ root, level });
        const binary = try std.fmt.allocPrint(arena, "{s}/program{d}", .{ root, level });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
        _ = try run(arena, &.{ "cc", object_path, "-o", binary });
        try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
    }
}

const inline_linkage =
    \\int printf(const char *format, ...);
    \\inline int exported_later(int x) { return x + 2; }
    \\extern inline int exported_later(int x);
    \\int exported_first(int x);
    \\inline int exported_first(int x) { return x + 3; }
    \\int main(void) {
    \\    printf("%d %d\n", exported_later(1), exported_first(1));
    \\    return 0;
    \\}
    \\
;

const gnu_extern_inline =
    \\int printf(const char *format, ...);
    \\void never_defined(void);
    \\extern inline __attribute__((gnu_inline)) void unused(void) { never_defined(); }
    \\extern inline __attribute__((gnu_inline)) int abs(int x) { return x < 0 ? -x : x; }
    \\int main(void) {
    \\    int (*taken)(int) = abs;
    \\    printf("%d %d\n", abs(-4), taken(-5));
    \\    return 0;
    \\}
    \\
;

const common_variables =
    \\int printf(const char *format, ...);
    \\int shared __attribute__((common));
    \\int main(void) {
    \\    shared += 3;
    \\    printf("%d\n", shared);
    \\    return 0;
    \\}
    \\
;

const type_generic =
    \\int printf(const char *format, ...);
    \\static int runs;
    \\static float pick_f(float x, int *out) { *out = 1; return x; }
    \\static double pick_d(double x, int *out) { *out = 2; return x; }
    \\static long double pick_l(long double x, int *out) { *out = 3; return x; }
    \\static float both_f(float x, float y) { return x + y; }
    \\static double both_d(double x, double y) { return x * y; }
    \\static long double both_l(long double x, long double y) { return x - y; }
    \\#define PICK(x, out) __builtin_tgmath(pick_f, pick_d, pick_l, x, out)
    \\#define BOTH(x, y) __builtin_tgmath(both_f, both_d, both_l, x, y)
    \\static float next(void) { runs++; return 6.0f; }
    \\int main(void) {
    \\    float f = 5; double d = 3; long double l = 2; int i = 4; char c = 1; int chosen;
    \\#define SHOW(x) do { double r = (double)PICK(x, &chosen); printf("%g %d %zu\n", r, chosen, sizeof PICK(x, &chosen)); } while (0)
    \\    SHOW(f); SHOW(d); SHOW(l); SHOW(i); SHOW(c); SHOW(next());
    \\    printf("%g %g %g %g\n", (double)BOTH(f, f), (double)BOTH(f, i), (double)BOTH(f, d), (double)BOTH(l, f));
    \\    printf("%d\n", runs);
    \\    return 0;
    \\}
    \\
;

test "type-generic math picks the function the system compiler would" {
    try behavesAsSystem(type_generic);
}

const branch_hints =
    \\int printf(const char *format, ...);
    \\static volatile int x = 1, y;
    \\static int foo(int z) {
    \\    if (__builtin_expect(x ? y != 0 : 0, z++)) return 7;
    \\    return z;
    \\}
    \\int main(void) {
    \\    printf("%d\n", foo(10));
    \\    return 0;
    \\}
    \\
;

test "the operands of a branch hint are all evaluated" {
    try behavesAsSystem(branch_hints);
}

const wide_switch =
    \\int printf(const char *format, ...);
    \\static int pick(__int128 value) {
    \\    switch (value) {
    \\    case -1: return 1;
    \\    case 0: return 2;
    \\    case 5 ... 7: return 3;
    \\    case 9: return 4;
    \\    default: return 5;
    \\    }
    \\}
    \\int main(void) {
    \\    for (int i = -2; i < 11; i++) printf("%d", pick(i));
    \\    printf(" %d %d\n", pick(((__int128)1 << 64) | 9), pick((__int128)0xffffffffffffffffu));
    \\    return 0;
    \\}
    \\
;

test "a switch on a 128-bit value compares all of it" {
    try behavesAsSystem(wide_switch);
}

const masked_shuffle =
    \\int printf(const char *, ...);
    \\typedef int v4 __attribute__((vector_size(16)));
    \\typedef double d2 __attribute__((vector_size(16)));
    \\typedef long l2 __attribute__((vector_size(16)));
    \\typedef unsigned char b16 __attribute__((vector_size(16)));
    \\typedef short s16 __attribute__((vector_size(32)));
    \\int main(void) {
    \\    volatile int seed = 3;
    \\    v4 a = {10, 20, 30, 40}, b = {50, 60, 70, 80};
    \\    v4 one = __builtin_shuffle(a, (v4){seed, 0, 5, -1});
    \\    v4 two = __builtin_shuffle(a, b, (v4){seed, 4, 9, -1});
    \\    d2 d = __builtin_shuffle((d2){1.5, 2.5}, (d2){3.5, 4.5}, (l2){seed, 0});
    \\    b16 x, m; for (int i = 0; i < 16; i++) x[i] = i * 3, m[i] = 15 - i + seed * 16;
    \\    b16 y = __builtin_shuffle(x, m);
    \\    s16 p, q; for (int i = 0; i < 16; i++) p[i] = i, q[i] = (i * 7 + seed) % 32;
    \\    s16 r = __builtin_shuffle(p, -p, q);
    \\    for (int i = 0; i < 4; i++) printf("%d %d ", one[i], two[i]);
    \\    printf("%g %g ", d[0], d[1]);
    \\    for (int i = 0; i < 16; i++) printf("%d %d ", y[i], r[i]);
    \\    printf("\n");
    \\    return 0;
    \\}
    \\
;

const attribute_arithmetic =
    \\int printf(const char *format, ...);
    \\typedef int ints __attribute__((vector_size(2 * 2 * sizeof(int))));
    \\typedef unsigned long wide __attribute__((__vector_size__((1 + 1) * sizeof(unsigned long int))));
    \\struct s { char c; int x __attribute__((aligned(sizeof(long long)))); char d __attribute__((aligned(4 * 8))); };
    \\int main(void) {
    \\    ints v = { 1, 2, 3, 4 };
    \\    v += v;
    \\    printf("%d %zu %zu %zu %zu\n", v[3], sizeof(ints), sizeof(wide), sizeof(struct s), _Alignof(struct s));
    \\    return 0;
    \\}
    \\
;

const wide_constants =
    \\int printf(const char *format, ...);
    \\typedef __int128 s128;
    \\typedef unsigned __int128 u128;
    \\#define ONE ((u128)1)
    \\#define BIG (((u128)0x0123456789abcdefull << 64) | 0xfedcba9876543210ull)
    \\#define NEG (-(s128)BIG)
    \\static void show(const void *p, int size) {
    \\    const unsigned char *b = p;
    \\    while (size) printf("%02x", b[--size]);
    \\    printf("\n");
    \\}
    \\#define SHOW(x) show(&(x), sizeof(x))
    \\static s128 a = -5;
    \\static u128 b = (ONE << 64) | 5, d = 0xffffffffffffffffull + ONE;
    \\static u128 arithmetic[] = { BIG * BIG, NEG / 7, NEG % 7, (u128)NEG / 7, NEG >> 33, (u128)NEG >> 33,
    \\    (s128)(ONE << 127) / -1, ~(s128)0 << 100, -ONE, !BIG };
    \\static int ordered[] = { NEG < 0, (u128)NEG < BIG, (s128)-1 < 0xffffffffffffffffull, -1 < ONE, (ONE << 64) != 0 };
    \\static s128 chosen[] = { 1 ? -1 : 0u, 0 ? ONE : -2, 0 ? 1 : (u128)-7, (long long)BIG, (int)NEG, (unsigned)-9 };
    \\static long long narrowed = 1 ? -1 : 0u;
    \\static double reals[] = { BIG, NEG, ~(u128)0, (double)(ONE << 100) + 0.5 };
    \\static float singles[] = { BIG, ~(u128)0 };
    \\static long double extended = NEG;
    \\static s128 truncated[] = { (s128)1e30, 1e30, (s128)-1.5e37, (s128)-0x1p127, (s128)1.25e30L, (s128)1e20 + 1,
    \\    ~(s128)1e20, -(s128)1e20, (s128)1e20 * (s128)1e10 };
    \\static u128 positive[] = { (u128)3e38, (u128)0x1.fffffffffffffffep127L };
    \\static struct { char c; u128 u; s128 s; } record = { 1, BIG, NEG };
    \\static struct { s128 a : 3; u128 b : 40; s128 c : 17; u128 d : 64; s128 e : 50; } fields = { -1, BIG, -1234, BIG, -77 };
    \\static struct { _Bool z : 1; int i : 9; u128 w : 33; } converted = { ONE << 64, 2.5, 1e9 };
    \\static _Bool truth = ONE << 64;
    \\static char *past = "hello" + (ONE << 64 | 2);
    \\_Static_assert((ONE << 64) > 0xffffffffffffffffull, "shift");
    \\_Static_assert(BIG >> 64 == 0x0123456789abcdefull, "high half");
    \\enum { low = (int)((ONE << 80) >> 70), next, negated = -(int)((s128)-7 * -1) };
    \\static char sized[(ONE << 66) / (ONE << 64)];
    \\static const char *pick(u128 value) {
    \\    switch (value) {
    \\    case 5: return "five";
    \\    case (ONE << 64) | 5: return "high";
    \\    case (ONE << 100) ... (ONE << 100) + 3: return "range";
    \\    case -1: return "ones";
    \\    }
    \\    return "none";
    \\}
    \\int main(void) {
    \\    SHOW(a); SHOW(b); SHOW(d); SHOW(arithmetic); SHOW(ordered); SHOW(chosen); SHOW(narrowed);
    \\    SHOW(reals); SHOW(singles); show(&extended, 10); SHOW(truncated); SHOW(positive);
    \\    show(&record.c, 1); SHOW(record.u); SHOW(record.s); SHOW(fields);
    \\    printf("%d %d %llu %d %s\n", converted.z, converted.i, (unsigned long long)converted.w, truth, past);
    \\    printf("%d %d %d %zu\n", low, next, negated, sizeof sized);
    \\    u128 keys[] = { 5, (ONE << 64) | 5, (ONE << 100) + 2, (ONE << 100) + 4, -1, ONE << 64 };
    \\    for (int i = 0; i < 6; i++) printf("%s ", pick(keys[i]));
    \\    printf("\n");
    \\    return 0;
    \\}
    \\
;

test "128 bit constant expressions behave as with the system compiler" {
    try behavesAsSystem(wide_constants);
}

test "constants that do not fit where they are used are refused" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sources = [_][]const u8{
        "int a[(unsigned __int128)1 << 80];",
        "enum { a = (__int128)1 << 80 };",
        "enum { a = 0xffffffffffffffffull, b };",
        "enum e : unsigned __int128 { a = -1 };",
        "__int128 x = (__int128)1e39;",
        "unsigned __int128 x = (unsigned __int128)-1.0;",
        "int x; __int128 y = (__int128)&x;",
        "void f(__int128 x) { switch (x) { case (__int128)1 << 80: case (__int128)1 << 80: break; } }",
    };
    for (sources) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "test.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
    }
}

test "a shuffle by a vector mask picks the elements the system compiler picks" {
    try behavesAsSystem(masked_shuffle);
}

test "attribute arguments may be arithmetic on sizes" {
    try behavesAsSystem(attribute_arithmetic);
}

const complex_arithmetic =
    \\int printf(const char *format, ...);
    \\typedef __builtin_va_list va_list;
    \\#define va_start(a, n) __builtin_va_start(a, n)
    \\#define va_arg(a, t) __builtin_va_arg(a, t)
    \\#define va_end(a) __builtin_va_end(a)
    \\#define complex _Complex
    \\#define I (__extension__ 1.0iF)
    \\#define CMPLX(x, y) __builtin_complex((double)(x), (double)(y))
    \\#define CMPLXF(x, y) __builtin_complex((float)(x), (float)(y))
    \\#define S(z) printf("%g,%g ", (double)__real__ (z), (double)__imag__ (z))
    \\static double complex global = 1.0 + 2.0 * I;
    \\static float complex globalf = CMPLXF(3, 4) * 2;
    \\static const double complex table[3] = { 1, I, -2.5 - 0.5 * I };
    \\struct holder { int k; double complex z; float complex w[2]; };
    \\static struct holder held = { 7, 2 * I, { 1.0f, 1.0f + 1.0iF } };
    \\static double complex twice(double complex z) { return z + z; }
    \\static float complex swapf(float complex a, int n, float complex b) { return n ? b : a; }
    \\static double complex total(int n, ...) {
    \\    va_list ap; va_start(ap, n); double complex s = 0;
    \\    for (int i = 0; i < n; i++) s += va_arg(ap, double complex);
    \\    va_end(ap); return s;
    \\}
    \\int main(void) {
    \\    volatile double d = 3; volatile float f = 2; volatile int i = 5;
    \\    double complex a = d + 4 * I, b = 1 - 2 * I; float complex c = f + I;
    \\    S(a + b); S(a - b); S(a * b); S(a / b); S(-a); S(~a); S(a + d); S(d - a); S(a * d); S(a / d); S(d / a); S(d * a);
    \\    S(c * c); S(c / f); S(c + a); S(c * i); printf("\n");
    \\    printf("%d %d %d %d %d\n", a == b, a != b, a == a, !a, a && b);
    \\    S(global); S(globalf); S(table[0]); S(table[1]); S(table[2]); S(held.z); S(held.w[0]); S(held.w[1]); printf("\n");
    \\    S(twice(a)); S(swapf(c, 1, 2 * c)); S(total(3, a, b, a)); printf("\n");
    \\    a += b; S(a); a *= 2; S(a); a -= I; S(a); a /= b; S(a); a++; S(a); printf("\n");
    \\    double complex z; __real__ z = 9; __imag__ z = -1; double *p = &__imag__ z; *p *= 3; S(z);
    \\    double r = z; int n = z; float complex narrowed = z; S(narrowed); printf("%g %d %zu %zu\n", r, n, sizeof z, sizeof narrowed);
    \\    double complex pick = i ? a : 0; S(pick); S(i ? c : b); S((double complex){ 5 }); printf("\n");
    \\    S(__builtin_conj(a)); S(__builtin_cimag(a)); S(__builtin_crealf(c)); S(CMPLX(d, -0.0)); S(d + CMPLX(0, -0.0));
    \\    S((CMPLX(__builtin_inf(), 0) * I)); S((1.0 + 2.0i) * 3.0j); printf("\n");
    \\    return 0;
    \\}
    \\
;

test "complex arithmetic behaves as with the system compiler" {
    try behavesAsSystem(complex_arithmetic);
}

const assembly_operands =
    \\int printf(const char *f, ...);
    \\int main(void) {
    \\    int x = 5, mem = 40, r, old = 2;
    \\    unsigned u = 0x01020304;
    \\    long sys;
    \\    __asm__("movl %1, %0" : "=r"(r) : "m"(mem));                printf("%d ", r);
    \\    __asm__ volatile("addl %1, %0" : "+m"(mem) : "r"(x));       printf("%d ", mem);
    \\    __asm__ volatile("lock; addl $1, %0" : "+m"(mem));          printf("%d ", mem);
    \\    __asm__ volatile("lock; xaddl %0, %1" : "+r"(old), "+m"(mem)); printf("%d %d ", old, mem);
    \\    __asm__("bswap %0" : "+r"(u));                              printf("%x ", u);
    \\    __asm__("incl %0" : "+m"(mem));                             printf("%d ", mem);
    \\    __asm__("lea 3(%1,%1,4), %0" : "=r"(r) : "r"((long)x));     printf("%d ", r);
    \\    __asm__("shll %%cl, %0" : "+r"(x) : "c"(3));                printf("%d ", x);
    \\    __asm__ volatile("syscall" : "=a"(sys) : "a"(39L) : "rcx", "r11", "memory"); printf("%d ", sys > 0);
    \\    __asm__("mov %[in], %[out]" : [out] "=r"(r) : [in] "rm"(mem)); printf("%d\n", r);
    \\    enum { step = 12 };
    \\    __asm__("addl %1, %0; addl %[twice], %0; subl $%c1, %0; addl $%n1, %0"
    \\        : "+r"(r) : "i"(step), [twice] "n"(2 * step));
    \\    __asm__("leal %c1(%0), %0; shll %2, %0" : "+r"(r) : "i"(sizeof(int) * 2), "I"(1));
    \\    __asm__("movl %1, %0" : "=r"(x) : "i"(-1u)); printf("%d %u\n", r, x);
    \\    return 0;
    \\}
;

test "asm with memory, named and locked operands behaves as with the system compiler" {
    try behavesAsSystem(assembly_operands);
}

test "checked overflow builtins behave as with the system compiler" {
    try behavesAsSystem(overflow);
}

test "brace elision and designators behave as with the system compiler" {
    try behavesAsSystem(initializers);
}

test "universal character names behave as with the system compiler" {
    try behavesAsSystem(universal_names);
}

test "floating point classification and parenthesized names behave as with the system compiler" {
    try behavesAsSystem(classification);
}

test "inline definitions make symbols as with the system compiler" {
    try behavesAsSystem(inline_linkage);
}

test "GNU extern inline definitions make no symbol" {
    try behavesAsSystem(gnu_extern_inline);
}

test "common variables behave as with the system compiler" {
    try behavesAsSystem(common_variables);
}

const enumerators_and_redesignation =
    \\int printf(const char *format, ...);
    \\enum { A = 1, B = 1ull << 40 };
    \\enum { C = 1, D = 0x80000000u };
    \\enum { E = -1, F = 0x7fffffff };
    \\enum { G = -1, H = 1l << 33, I };
    \\enum { J = 0xffffffffu, K, L = K + 1 };
    \\struct bits { int a : 4; unsigned b : 4; };
    \\static struct bits redesignated = { .a = 15, .b = 7, .a = 1 };
    \\int main(void) {
    \\    long b = B, d = D, e = E, i = I;
    \\    struct bits local = { .b = 9, .a = 2, .b = 4 };
    \\    printf("%ld %ld %ld %ld %ld\n", b, d, e, i, (long)L);
    \\    printf("%zu %zu %zu %zu %zu %zu\n", sizeof A, sizeof B, sizeof D, sizeof F, sizeof G, sizeof J);
    \\    printf("%d %u %d %u\n", redesignated.a, redesignated.b, local.a, local.b);
    \\    return 0;
    \\}
;

test "wide enumerators and repeated designators behave as with the system compiler" {
    try behavesAsSystem(enumerators_and_redesignation);
}
