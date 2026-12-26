const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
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

test "SSE2 intrinsics from the system headers behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });

    const source = try std.fs.path.join(arena, &.{ root, "intrinsics.c" });
    const reference = try std.fs.path.join(arena, &.{ root, "reference" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = source, .data = program });
    _ = try run(arena, &.{ "cc", "-w", source, "-o", reference });
    const expected = try run(arena, &.{reference});

    const system = try systemOptions(arena);
    for ([_]u8{ 0, 2 }) |level| {
        for ([_]bool{ false, true }) |pic| {
            const result = try crucible.compile(
                gpa,
                arena,
                std.testing.io,
                "intrinsics.c",
                program,
                system,
                .{ .optimization = level, .pic = pic },
            );
            const object = switch (result) {
                .object => |bytes| bytes,
                .failed => |diagnostic| {
                    std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                    return error.TestUnexpectedResult;
                },
            };
            const object_path = try std.fmt.allocPrint(arena, "{s}/intrinsics{d}{any}.o", .{ root, level, pic });
            const binary = try std.fmt.allocPrint(arena, "{s}/intrinsics{d}{any}", .{ root, level, pic });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
            _ = try run(arena, &.{ "cc", object_path, "-o", binary });
            try std.testing.expectEqualStrings(expected, try run(arena, &.{binary}));
        }
    }
}
