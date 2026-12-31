const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

// NOTE: compiled by gcc as `g_` and by crucible as `c_`, and each side calls the `OTHER` one.
const shapes =
    \\#define offsetof(T, m) __builtin_offsetof(T, m)
    \\typedef __int128 loose_wide __attribute__((aligned(1)));
    \\typedef int loose_int __attribute__((aligned(2)));
    \\struct aligned_pointer { char c; _Alignas(16) void *p; };
    \\struct aligned_function { char c; _Alignas(32) void (*f)(void); };
    \\struct aligned_array_pointer { _Alignas(32) long (*m)[3]; };
    \\struct aligned_arrays { char c; _Alignas(16) void *a[3]; char d; };
    \\struct aligned_both { char c; _Alignas(16) struct { int x; } s, *p; };
    \\union aligned_packed { _Alignas(16) int *m; char c; } __attribute__((packed));
    \\struct lowered { char c; loose_int i; loose_wide w; };
    \\struct wide { __int128 x; };
    \\struct wide_pair { unsigned __int128 x; long y; };
    \\union wide_union { __int128 x; double d; };
    \\struct wide_loose { loose_wide w; };
    \\struct unnamed_after_float { float f; int : 8; };
    \\struct unnamed_after_double { double f; int : 8; };
    \\struct zero_after_float { float f; int : 0; };
    \\union zero_beside_float { float f; int : 0; };
    \\struct named_and_unnamed { long : 31; char c; };
    \\struct straddling { unsigned a : 7; char b : 2 __attribute__((packed)); unsigned c : 25; unsigned d : 3; };
    \\#pragma pack(push, 8)
    \\struct pragma_packed { char c; unsigned long long m : 23 __attribute__((packed)); };
    \\#pragma pack(pop)
    \\struct empty_array_inside { float f; int z[0]; };
    \\struct empty_array_aligned { double f; long z[0]; float g; };
    \\struct empty_array_misplaced { char a; int z[0]; char b[4]; } __attribute__((packed));
    \\struct large { long a, b, c; };
    \\typedef enum { below = -1, above = 200 } __attribute__((packed)) packed_signed;
    \\enum __attribute__((packed)) packed_byte { last_byte = 255 };
    \\struct packed_enums { char c; packed_signed s; enum packed_byte b; };
    \\
    \\#define SHAPES(X) \
    \\    X(struct aligned_pointer, p1, v.c = 1; v.p = (void *)64, v.c + (long)v.p) \
    \\    X(struct aligned_function, p2, v.c = 2; v.f = (void (*)(void))128, v.c + (long)v.f) \
    \\    X(struct aligned_array_pointer, p3, v.m = (long (*)[3])256, (long)v.m) \
    \\    X(struct aligned_arrays, p4, v.c = 3; v.a[2] = (void *)32; v.d = 4, v.c + (long)v.a[2] + v.d * 1000) \
    \\    X(struct aligned_both, p5, v.c = 5; v.s.x = 6; v.p = (void *)&shared, v.c + v.s.x * 100 + (v.p != 0)) \
    \\    X(union aligned_packed, p6, v.m = (int *)512, (long)v.m) \
    \\    X(struct lowered, p7, v.c = 1; v.i = 2; v.w = 3, v.c + v.i * 10 + (long)v.w * 100) \
    \\    X(struct wide, w1, v.x = ((__int128)7 << 64) + 9, (long)(v.x >> 64) * 1000 + (long)v.x) \
    \\    X(struct wide_pair, w2, v.x = ((__int128)3 << 64) + 4; v.y = 5, (long)(v.x >> 64) * 100 + (long)v.x * 10 + v.y) \
    \\    X(union wide_union, w3, v.x = ((__int128)8 << 64) + 2, (long)(v.x >> 64) * 100 + (long)v.x) \
    \\    X(struct wide_loose, w4, v.w = 11, (long)v.w) \
    \\    X(struct unnamed_after_float, u1, v.f = 1.5f, (long)(v.f * 2)) \
    \\    X(struct unnamed_after_double, u2, v.f = 2.5, (long)(v.f * 2)) \
    \\    X(struct zero_after_float, u3, v.f = 3.5f, (long)(v.f * 2)) \
    \\    X(union zero_beside_float, u4, v.f = 4.5f, (long)(v.f * 2)) \
    \\    X(struct named_and_unnamed, u5, v.c = 12, v.c) \
    \\    X(struct straddling, b1, v.a = 100; v.b = -1; v.c = 70000; v.d = 5, v.a + v.b * 1000 + v.c * 10000l + v.d) \
    \\    X(struct pragma_packed, b2, v.c = 9; v.m = 5000000, v.c + v.m * 10l) \
    \\    X(struct empty_array_inside, z1, v.f = 5.5f, (long)(v.f * 2)) \
    \\    X(struct empty_array_aligned, z2, v.f = 6.5; v.g = 7.5f, (long)(v.f * 2) * 100 + (long)(v.g * 2)) \
    \\    X(struct empty_array_misplaced, z3, v.a = 13; v.b[3] = 14, v.a * 100 + v.b[3]) \
    \\    X(struct large, l1, v.a = 1; v.b = 2; v.c = 3, v.a * 100 + v.b * 10 + v.c) \
    \\    X(struct packed_enums, e1, v.c = 1; v.s = above; v.b = last_byte, v.c + v.s * 10 + v.b * 10000)
    \\
    \\#define JOIN2(a, b) a##b
    \\#define JOIN(a, b) JOIN2(a, b)
    \\static int shared;
    \\
    \\#define DEFINE(T, n, set, sum) \
    \\    static long sum_##n(T v) { return sum; } \
    \\    T JOIN(SIDE, make_##n)(void) { T v; __builtin_memset(&v, 0, sizeof v); set; return v; } \
    \\    long JOIN(SIDE, take_##n)(T x, long mid, T y, double last) { \
    \\        return sum_##n(x) + sum_##n(y) * 3 + mid * 5 + (long)last; } \
    \\    long JOIN(SIDE, full_##n)(long a, long b, long c, long d, long e, double f, T x, long mid, T y) { \
    \\        return a + b * 2 + c * 3 + d * 4 + e * 5 + (long)f + sum_##n(x) * 7 + mid * 11 + sum_##n(y) * 13; } \
    \\    long JOIN(SIDE, many_##n)(int count, ...) { \
    \\        __builtin_va_list list; __builtin_va_start(list, count); long total = 0; \
    \\        for (int i = 0; i < count; i++) total = total * 3 + sum_##n(__builtin_va_arg(list, T)); \
    \\        total = total * 3 + __builtin_va_arg(list, long); __builtin_va_end(list); return total; }
    \\SHAPES(DEFINE)
    \\
    \\#define LAYOUT(T, n, set, sum) out[at++] = sizeof(T); out[at++] = _Alignof(T);
    \\#define OFFSET(T, m) out[at++] = offsetof(T, m);
    \\#define OBJECT(x) out[at++] = _Alignof(x); out[at++] = (unsigned long)&x % _Alignof(x);
    \\static _Alignas(64) void *aligned_global;
    \\int JOIN(SIDE, layout)(unsigned long *out) {
    \\    int at = 0;
    \\    SHAPES(LAYOUT)
    \\    OFFSET(struct aligned_pointer, p) OFFSET(struct aligned_function, f) OFFSET(struct aligned_arrays, a)
    \\    OFFSET(struct aligned_arrays, d) OFFSET(struct aligned_both, s) OFFSET(struct aligned_both, p)
    \\    OFFSET(struct lowered, i) OFFSET(struct lowered, w) OFFSET(struct empty_array_misplaced, b)
    \\    _Alignas(64) int *local;
    \\    static _Alignas(32) char (*kept)[3];
    \\    _Alignas(16) char text[] = "abc";
    \\    OBJECT(aligned_global) OBJECT(local) OBJECT(kept) OBJECT(text)
    \\    return at;
    \\}
    \\
;

const checks =
    \\int printf(const char *format, ...);
    \\int c_layout(unsigned long *out);
    \\int g_layout(unsigned long *out);
    \\
    \\#define CHECK(T, n, set, sum) { \
    \\    T JOIN(OTHER, make_##n)(void); \
    \\    long JOIN(OTHER, take_##n)(T, long, T, double); \
    \\    long JOIN(OTHER, full_##n)(long, long, long, long, long, double, T, long, T); \
    \\    long JOIN(OTHER, many_##n)(int, ...); \
    \\    T mine = JOIN(SIDE, make_##n)(), theirs = JOIN(OTHER, make_##n)(); \
    \\    if (sum_##n(mine) != sum_##n(theirs)) { printf("make " #n "\n"); bad = 1; } \
    \\    if (JOIN(OTHER, take_##n)(mine, 7, mine, 2.0) != JOIN(SIDE, take_##n)(mine, 7, mine, 2.0)) { \
    \\        printf("take " #n "\n"); bad = 1; } \
    \\    if (c_full_##n(1, 2, 3, 4, 5, 6.0, mine, 7, mine) != JOIN(SIDE, full_##n)(1, 2, 3, 4, 5, 6.0, mine, 7, mine)) { \
    \\        printf("full " #n "\n"); bad = 1; } \
    \\    if (_Alignof(T) <= 16 && \
    \\        JOIN(OTHER, many_##n)(3, mine, mine, mine, 17l) != JOIN(SIDE, many_##n)(3, mine, mine, mine, 17l)) { \
    \\        printf("variadic " #n "\n"); bad = 1; } }
    \\
;

// NOTE: INGOT cannot yet pass variadic arguments aligned past 16 bytes, so those are left out of `many_`.
// `g_check` has gcc call into crucible, and `c_check` crucible into gcc.
const caller =
    \\int JOIN(SIDE, check)(void) {
    \\    int bad = 0;
    \\    SHAPES(CHECK)
    \\    return bad;
    \\}
    \\
;

const entry =
    \\int printf(const char *format, ...);
    \\int c_layout(unsigned long *out);
    \\int g_layout(unsigned long *out);
    \\int g_check(void);
    \\int c_check(void);
    \\int main(void) {
    \\    unsigned long ours[256], theirs[256];
    \\    int count = g_layout(theirs);
    \\    int bad = c_layout(ours) != count;
    \\    for (int i = 0; i < count; i++) {
    \\        if (ours[i] != theirs[i]) { printf("layout %d: gcc %lu, crucible %lu\n", i, theirs[i], ours[i]); bad = 1; }
    \\    }
    \\    bad |= g_check();
    \\    bad |= c_check();
    \\    return bad;
    \\}
    \\
;

fn run(arena: std.mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (result.term.success()) return;
    std.debug.print("{s} failed\n{s}{s}", .{ argv[0], result.stdout, result.stderr });
    return error.ToolFailed;
}

test "records have gcc's layout and pass by value to and from it" {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    run(arena, &.{ "gcc", "--version" }) catch return error.SkipZigTest;

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{temporary.sub_path});

    // NOTE: gcc's side names the callee `c_`, and crucible's is given the two sides the other way round.
    const gcc_side = "#define SIDE g_\n#define OTHER c_\n" ++ shapes ++ checks ++ caller;
    const crucible_side = "#define SIDE c_\n#define OTHER g_\n" ++ shapes ++ checks ++ caller;

    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "gcc.c", .data = gcc_side });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "main.c", .data = entry });

    const source_path = try std.fs.path.join(arena, &.{ root, "crucible.c" });
    const result = try crucible.compile(gpa, arena, std.testing.io, source_path, crucible_side, .{}, .{});
    const object = switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("compile failed: {d}: {s}\n", .{ diagnostic.line, diagnostic.message });
            return error.TestUnexpectedResult;
        },
    };
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "crucible.o", .data = object });

    const gcc_object = try std.fs.path.join(arena, &.{ root, "gcc.o" });
    const gcc_path = try std.fs.path.join(arena, &.{ root, "gcc.c" });
    try run(arena, &.{ "gcc", "-w", "-O2", "-c", gcc_path, "-o", gcc_object });

    const executable = try std.fs.path.join(arena, &.{ root, "records" });
    const main_path = try std.fs.path.join(arena, &.{ root, "main.c" });
    const crucible_object = try std.fs.path.join(arena, &.{ root, "crucible.o" });
    try run(arena, &.{ "gcc", "-w", main_path, gcc_object, crucible_object, "-o", executable });
    try run(arena, &.{executable});
}
