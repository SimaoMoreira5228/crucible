const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const intrinsics =
    \\#include <emmintrin.h>
    \\int printf(const char *format, ...);
    \\
    \\static void show(__m128i v) {
    \\    unsigned out[4];
    \\    _mm_storeu_si128((__m128i *)out, v);
    \\    printf("%08x %08x %08x %08x\n", out[0], out[1], out[2], out[3]);
    \\}
    \\__attribute__((noinline)) static void shifts(__m128i v, int n) {
    \\    show(_mm_slli_epi16(v, n));
    \\    show(_mm_slli_epi32(v, n));
    \\    show(_mm_slli_epi64(v, n));
    \\    show(_mm_srli_epi16(v, n));
    \\    show(_mm_srli_epi32(v, n));
    \\    show(_mm_srli_epi64(v, n));
    \\    show(_mm_srai_epi16(v, n));
    \\    show(_mm_srai_epi32(v, n));
    \\}
    \\int main(void) {
    \\    __m128i a = _mm_set_epi32(4, -3, 2, -1), b = _mm_set1_epi32(0x01830585);
    \\    __m128i x = _mm_set_epi32(0x80000001, 0x7fffffff, 0x8000ffff, 0x00018000);
    \\    show(_mm_add_epi32(a, b));
    \\    show(_mm_sub_epi8(a, b));
    \\    show(_mm_add_epi16(a, x));
    \\    show(_mm_cmpeq_epi8(a, _mm_set1_epi8(-1)));
    \\    show(_mm_or_si128(a, _mm_and_si128(x, b)));
    \\    show(_mm_xor_si128(x, _mm_andnot_si128(a, b)));
    \\    show(_mm_loadu_si128((const __m128i *)((const char *)&x + 0)));
    \\    show(_mm_loadl_epi64(&x));
    \\    show(_mm_set1_epi16(-7));
    \\    show(_mm_set1_epi8(90));
    \\    show(_mm_setzero_si128());
    \\    show(_mm_mul_epu32(a, x));
    \\    show(_mm_shuffle_epi32(x, 0x1b));
    \\    show(_mm_shuffle_epi32(x, 0xee));
    \\    for (int n = 0; n < 72; n += 7) shifts(x, n);
    \\    shifts(x, -1);
    \\    show(_mm_slli_epi64(x, 3));
    \\    printf("%d %d %d\n", _mm_movemask_epi8(x), _mm_movemask_epi8(_mm_cmpeq_epi32(a, a)), _mm_movemask_epi8(b));
    \\    printf("%d %d\n", _mm_cvtsi128_si32(x), _mm_extract_epi16(x, 3));
    \\    show(_mm_insert_epi16(x, 0x1234, 5));
    \\    _mm_prefetch((const char *)&x, _MM_HINT_T0);
    \\    __m128d d = _mm_mul_pd(_mm_set_pd(2.0, -3.0), _mm_set1_pd(1.5));
    \\    double values[2];
    \\    _mm_storeu_pd(values, d);
    \\    printf("%g %g %d\n", values[0], values[1], _mm_movemask_pd(d));
    \\    __m128 f = _mm_add_ps(_mm_set_ps(1, -2, 3, -4), _mm_set1_ps(0.5f));
    \\    float floats[4];
    \\    _mm_storeu_ps(floats, f);
    \\    printf("%g %g %g %g %d\n", floats[0], floats[1], floats[2], floats[3], _mm_movemask_ps(f));
    \\    return 0;
    \\}
    \\
;

const assembly =
    \\#include <stdio.h>
    \\#define GUARD(v) __asm__("" : "+r"(v))
    \\static unsigned cpu(unsigned long *flags) {
    \\    unsigned f1a = 0, f1c = 0, f1d = 0, f7b = 0, f7c = 0, n;
    \\    __asm__("pushq %%rbx\n\t" "cpuid\n\t" "popq %%rbx\n\t" : "=a"(n) : "a"(0) : "rcx", "rdx");
    \\    if (n >= 1) {
    \\        __asm__("pushq %%rbx\n\t" "cpuid\n\t" "popq %%rbx\n\t" : "=a"(f1a), "=c"(f1c), "=d"(f1d) : "a"(1) :);
    \\    }
    \\    if (n >= 7) {
    \\        __asm__("pushq %%rbx\n\t" "cpuid\n\t" "movq %%rbx, %%rax\n\t" "popq %%rbx"
    \\                : "=a"(f7b), "=c"(f7c) : "a"(7), "c"(0) : "rdx");
    \\    }
    \\    *flags = ((unsigned long)f1c << 32) | f1d;
    \\    return n ^ f7b ^ f7c;
    \\}
    \\static int copy(int value) {
    \\    int result;
    \\    __asm__("# a comment; not a statement\n\t" "{movl %1, %0|mov %0, %1}" : "=r"(result) : "r"(value));
    \\    return result;
    \\}
    \\static unsigned direct(void) {
    \\    unsigned a, b, c, d;
    \\    __asm__ __volatile__("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "0"(0), "2"(0));
    \\    return b ^ c ^ d;
    \\}
    \\__attribute__((noinline)) static long loop(const long *p, long n) {
    \\    long s = 0, t = 1, u = 2, v = 3, w = 4, x = 5, y = 6;
    \\    for (long i = 0; i < n; i++) {
    \\        __asm__(".p2align 4");
    \\        __asm__("nop");
    \\        long e = p[i];
    \\        GUARD(e);
    \\        long m;
    \\        __asm__("movq %1, %0" : "=r"(m) : "r"(e) : "cc", "memory");
    \\        s += m; t ^= s; u += t >> 3; v += u ^ m; w += v; x ^= w + i; y += x;
    \\    }
    \\    __asm__ volatile("" : : "r"(s), "m"(*p) : "memory");
    \\    return s ^ t ^ u ^ v ^ w ^ x ^ y;
    \\}
    \\int main(void) {
    \\    static long data[1000];
    \\    for (int i = 0; i < 1000; i++) data[i] = i * 2654435761L;
    \\    unsigned long flags;
    \\    unsigned id = cpu(&flags);
    \\    unsigned long word = 41; unsigned small = 7; unsigned char byte = 200;
    \\    GUARD(word); GUARD(small);
    \\    __asm__("movl %k1, %k0" : "+r"(small) : "r"(word));
    \\    __asm__("movl %k1, %k0" : "=r"(byte) : "r"(small));
    \\    __asm__("mfence"); __asm__ volatile("pause; lfence"); __asm__("rep; nop");
    \\    printf("%u %lx %u %lu %u %u %ld %d\n", id, flags & 0xffffff, direct(), word, small, byte, loop(data, 1000), copy((int)small));
    \\    return 0;
    \\}
;

fn hostHasAvx2() bool {
    return builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .avx2);
}

fn run(arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\n{s}\n", .{ argv[0], result.term, result.stderr });
        return error.ToolFailed;
    }
    return result.stdout;
}

// NOTE: the headers come from the system compiler, along with the macros they expect.
fn systemOptions(arena: std.mem.Allocator) !crucible.Options {
    const macros = try run(arena, &.{ "cc", "-E", "-dM", "-xc", "/dev/null" });
    const search = try std.process.run(arena, std.testing.io, .{
        .argv = &.{ "cc", "-E", "-Wp,-v", "-xc", "/dev/null" },
    });
    var directories: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, search.stderr, '\n');
    var listing = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#include <...>")) {
            listing = true;
        } else if (std.mem.startsWith(u8, line, "End of search list")) {
            break;
        } else if (listing) {
            try directories.append(arena, std.mem.trim(u8, line, " "));
        }
    }
    return .{ .directories = directories.items, .predefines = macros };
}

// NOTE: what the driver adds for `-mavx2`.
fn avx2Options(arena: std.mem.Allocator) !crucible.Options {
    var options = try systemOptions(arena);
    const macros = "#define __AVX__ 1\n#define __AVX2__ 1\n";
    options.predefines = try std.mem.concat(arena, u8, &.{ options.predefines, macros });
    options.directories = try std.mem.concat(arena, []const u8, &.{ &.{"lib/include"}, options.directories });
    return options;
}

// NOTE: what the driver adds for `-msse4.1`.
fn sse41Options(arena: std.mem.Allocator) !crucible.Options {
    var options = try ownHeaderOptions(arena);
    const macros = "#define __SSE3__ 1\n#define __SSSE3__ 1\n#define __SSE4_1__ 1\n";
    options.predefines = try std.mem.concat(arena, u8, &.{ options.predefines, macros });
    return options;
}

// NOTE: `dispatched` is AVX2 asked for by single functions of a program built without `-mavx2`.
const Target = enum { sse2, sse41, avx2, dispatched };

fn ownHeaderOptions(arena: std.mem.Allocator) !crucible.Options {
    var options = try systemOptions(arena);
    options.directories = try std.mem.concat(arena, []const u8, &.{ &.{"lib/include"}, options.directories });
    return options;
}

// NOTE: compiles and runs the program, and expects the output the system compiler's build gives.
fn behavesAsSystem(program: []const u8, target: Target) !void {
    const avx2 = target == .avx2;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "program.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    // NOTE: unoptimized, gcc keeps locals below the stack pointer, where a template that pushes overwrites them.
    const extension = switch (target) {
        .sse2, .dispatched => "-msse2",
        .sse41 => "-msse4.1",
        .avx2 => "-mavx2",
    };
    _ = try run(arena, &.{ "cc", "-w", "-O2", extension, source, "-o", reference });
    const expected = try run(arena, &.{reference});

    const system = switch (target) {
        .sse2 => try systemOptions(arena),
        .sse41 => try sse41Options(arena),
        .avx2 => try avx2Options(arena),
        .dispatched => try ownHeaderOptions(arena),
    };
    for ([_]u8{ 0, 2 }) |level| {
        for ([_]bool{ false, true }) |pic| {
            const result = try crucible.compile(
                gpa,
                arena,
                std.testing.io,
                "program.c",
                program,
                system,
                .{ .optimization = level, .pic = pic, .avx2 = avx2, .sse = if (target == .sse41) .sse41 else .baseline },
            );
            const object = switch (result) {
                .object => |bytes| bytes,
                .failed => |diagnostic| {
                    std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                    return error.TestUnexpectedResult;
                },
            };
            const object_path = try std.fmt.allocPrint(arena, "{s}/program{d}{any}.o", .{ root, level, pic });
            const binary = try std.fmt.allocPrint(arena, "{s}/program{d}{any}", .{ root, level, pic });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
            _ = try run(arena, &.{ "cc", object_path, "-o", binary });
            try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
        }
    }
}

test "SSE2 intrinsics from the system headers behave as with the system compiler" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    try behavesAsSystem(intrinsics, .sse2);
}

test "GNU inline assembly behaves as with the system compiler" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    try behavesAsSystem(assembly, .sse2);
}

test "SSE4.1 intrinsics behave as with the system compiler" {
    if (builtin.cpu.arch != .x86_64 or !builtin.cpu.has(.x86, .sse4_1)) return error.SkipZigTest;
    try behavesAsSystem(@embedFile("sse41/intrinsics.c"), .sse41);
}

test "AVX2 intrinsics behave as with the system compiler" {
    if (!hostHasAvx2()) return error.SkipZigTest;
    try behavesAsSystem(@embedFile("avx2/intrinsics.c"), .avx2);
}

test "functions that target AVX2 use its intrinsics without -mavx2" {
    if (!hostHasAvx2()) return error.SkipZigTest;
    try behavesAsSystem(@embedFile("avx2/dispatched.c"), .dispatched);
}

// NOTE: each half of a program is built by one compiler and called by the other.
test "AVX2 calls agree with the system compiler in both directions" {
    if (!hostHasAvx2()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });
    const system = try avx2Options(arena);
    const reference = [_][]const u8{ "cc", "-w", "-O2", "-mavx2", "-fno-strict-aliasing", "-c" };

    const varargs = try std.fmt.allocPrint(arena, "{s}/varargs.o", .{root});
    _ = try run(arena, &(reference ++ .{ "tests/avx2/varargs.c", "-o", varargs }));
    var theirs: [2][]const u8 = undefined;
    for ([_][]const u8{ "caller", "callee" }, &theirs) |name, *object| {
        const source = try std.fmt.allocPrint(arena, "tests/avx2/{s}.c", .{name});
        object.* = try std.fmt.allocPrint(arena, "{s}/{s}.o", .{ root, name });
        _ = try run(arena, &(reference ++ .{ source, "-o", object.* }));
    }
    const binary = try std.fmt.allocPrint(arena, "{s}/program", .{root});
    _ = try run(arena, &.{ "cc", theirs[0], theirs[1], varargs, "-o", binary });
    const expected = try run(arena, &.{binary});

    for ([_]u8{ 0, 2 }) |level| {
        var ours: [2][]const u8 = undefined;
        for ([_][]const u8{ "caller", "callee" }, &ours) |name, *object| {
            const path = try std.fmt.allocPrint(arena, "tests/avx2/{s}.c", .{name});
            const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .unlimited);
            const options: crucible.Settings = .{ .optimization = level, .avx2 = true };
            const result = try crucible.compile(gpa, arena, std.testing.io, path, source, system, options);
            const bytes = switch (result) {
                .object => |bytes| bytes,
                .failed => |diagnostic| {
                    std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                    return error.TestUnexpectedResult;
                },
            };
            object.* = try std.fmt.allocPrint(arena, "{s}/{s}{d}.o", .{ root, name, level });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object.*, .data = bytes });
        }
        for ([_][2][]const u8{ .{ ours[0], theirs[1] }, .{ theirs[0], ours[1] }, ours }) |pair| {
            _ = try run(arena, &.{ "cc", pair[0], pair[1], varargs, "-o", binary });
            try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
        }
    }
}

test "a function targeting AVX2 compiles as baseline code without -mavx2" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source = "__attribute__((target(\"avx2\"))) int f(int a) { return a + 1; }\n";
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "ok.c", source, .{}, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, result.object, "target(avx2)") != null);
}

const forced_sse41 =
    "#pragma GCC push_options\n#pragma GCC target(\"sse4.1\")\n" ++
    "static inline __attribute__((always_inline)) int forced(int a) { return a; }\n" ++
    "#pragma GCC pop_options\n";

test "a forced inline function is called only from functions with its target features" {
    const refused = [_][]const u8{
        forced_sse41 ++ "int f(int a) { return forced(a); }\n",
        "static inline __attribute__((always_inline, target(\"avx2\"))) int forced(int a) { return a; }\n" ++
            "__attribute__((target(\"sse4.1\"))) int f(int a) { return forced(a); }\n",
    };
    const accepted = [_][]const u8{
        forced_sse41 ++ "__attribute__((target(\"avx2\"))) int f(int a) { return forced(a); }\n",
        forced_sse41 ++ "#pragma GCC target(\"sse4.1\")\nint f(int a) { return forced(a); }\n",
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (refused) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "bad.c", source, .{}, .{ .emit = .ir });
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "target features") != null),
        }
    }
    for (accepted) |source| {
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "ok.c", source, .{}, .{ .emit = .ir });
        try std.testing.expect(result == .object);
    }
}

test "an unused static function is checked against the command line's features" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source = "static inline __attribute__((always_inline, target(\"avx2\"))) int forced(int a) { return a; }\n" ++
        "static inline int unused(int a) { return forced(a); }\n";
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "ok.c", source, .{}, .{ .emit = .ir, .avx2 = true });
    try std.testing.expect(result == .object);
}

test "the library's fabs is computed in place, a static one is called" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const library = "double fabs(double); float fabsf(float);\ndouble f(double a, float b) { return fabs(a) + fabsf(b) + __builtin_fabs(a); }\n";
    const own = "static double fabs(double a) { return a; }\ndouble f(double a) { return fabs(a); }\n";
    const inlined = try crucible.compile(gpa, arena.allocator(), std.testing.io, "a.c", library, .{}, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, inlined.object, "@fabs") == null);
    const called = try crucible.compile(gpa, arena.allocator(), std.testing.io, "b.c", own, .{}, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, called.object, "@fabs") != null);
}

test "AVX2 forms that are not supported are diagnosed" {
    const cases = [_]struct { []const u8, bool, []const u8 }{
        .{ "typedef int w __attribute__((vector_size(32)));\n__attribute__((target(\"avx2\"))) w f(w a) { return a; }\n", false, "needs -mavx2" },
        .{ "__attribute__((target(\"avx512f\"))) int f(void) { return 0; }\n", true, "not supported" },
        .{ "typedef int w __attribute__((vector_size(32)));\nstruct s { w v; }; void g(struct s); void f(struct s *p) { g(*p); }\n", true, "wrapping a 256-bit vector" },
        .{ "int f(void) { return __builtin_cpu_supports(\"tbm\"); }\n", false, "does not know this feature" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "bad.c", entry[0], .{}, .{ .emit = .ir, .avx2 = entry[1] });
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, entry[2]) != null),
        }
    }
}
