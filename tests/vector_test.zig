const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const program =
    \\int printf(const char *format, ...);
    \\typedef int v4si __attribute__((vector_size(16)));
    \\typedef unsigned char v16qu __attribute__((__vector_size__(16)));
    \\typedef signed char v16qi __attribute__((vector_size(16)));
    \\typedef short v8hi __attribute__((vector_size(16)));
    \\typedef unsigned long long v2du __attribute__((vector_size(16)));
    \\typedef float v4sf __attribute__((vector_size(16)));
    \\typedef double v2df __attribute__((vector_size(16)));
    \\typedef int __m64 __attribute__((__vector_size__(8), __may_alias__));
    \\typedef long long __m128i __attribute__((__vector_size__(16), __may_alias__));
    \\typedef long long __m128i_u __attribute__((__vector_size__(16), __may_alias__, __aligned__(1)));
    \\typedef int v8si __attribute__((vector_size(32)));
    \\__attribute__((vector_size(16))) int direct;
    \\
    \\static const v4si table = { 1, -2, 3, -4 };
    \\v4sf scale = { 1.5f, 2.0f };
    \\v4si pairs[2] = { { 1, 2, 3, 4 }, { 5 } };
    \\
    \\static void show(const char *name, v4si v) { printf("%s %d %d %d %d\n", name, v[0], v[1], v[2], v[3]); }
    \\static void showf(const char *name, v4sf v) { printf("%s %g %g %g %g\n", name, v[0], v[1], v[2], v[3]); }
    \\
    \\__attribute__((noinline)) static v4si add(v4si a, v4si b) { return a + b; }
    \\__attribute__((noinline)) static v4sf many(v4sf a, int n, v4sf b, v4sf c, v4sf d, v4sf e, v4sf f, v4sf g, v4sf h, v4sf i, double x, v4sf j) {
    \\    return a + b * 2 + c + d + e + f + g + h + i * 100 + j * 1000 + (float)n + (float)x;
    \\}
    \\__attribute__((noinline)) static __m64 narrow(__m64 a, __m64 b) { return a * b; }
    \\static __m128i make(long long q1, long long q0) { return __extension__ (__m128i){ q0, q1 }; }
    \\static __m128i load(__m128i_u const *p) { return *p; }
    \\static v4si pick(int c, v4si a, v4si b) { return c ? a : b; }
    \\
    \\int main(void) {
    \\    v4si a = { 1, 2, 3, 4 }, b = { 10, 20, -30, 40 };
    \\    show("add", add(a, b));
    \\    show("sub", a - b);
    \\    show("mul", a * b);
    \\    show("div", b / a);
    \\    show("rem", b % a);
    \\    show("bits", (a & b) | (a ^ 5));
    \\    show("shl", a << 3);
    \\    show("shr", b >> a);
    \\    show("neg", -a);
    \\    show("not", ~a);
    \\    show("eq", a == (v4si){ 1, 0, 3, 0 });
    \\    show("lt", b < a);
    \\    show("scalar", 100 - a);
    \\    a += b;
    \\    a[2] = 99;
    \\    a[3] += 1;
    \\    show("assigned", a);
    \\    int *lanes = (int *)&a;
    \\    lanes[0] = -7;
    \\    show("pointer", a);
    \\    printf("sum %d %d\n", add(a, b)[1], (a * 2)[3]);
    \\    show("table", table);
    \\    show("global", pairs[0] + pairs[1]);
    \\    direct[1] = 5;
    \\    show("direct", direct);
    \\    show("pick", pick(1, a, b) - pick(0, a, b));
    \\
    \\    v16qu bytes = { 250, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 255 };
    \\    v16qu more = bytes * 3 + 10;
    \\    v16qu shifted = more >> 2;
    \\    v16qi chars = (v16qi)more;
    \\    v16qi less = chars < 0;
    \\    for (int i = 0; i < 16; i++) printf("%d/%d/%d/%d ", more[i], shifted[i], chars[i] >> 1, less[i]);
    \\    printf("\n");
    \\    v8hi words = { 1000, -1000, 30000, -30000, 5, -5, 0, 1 };
    \\    v8hi w = (words << 4) >> 3;
    \\    v8hi d = words / 7;
    \\    for (int i = 0; i < 8; i++) printf("%d,%d ", w[i], d[i]);
    \\    printf("\n");
    \\    v2du wide = { 0x8000000000000000ull, 12345 };
    \\    v2du quotient = wide / 7 * 3 - 1;
    \\    printf("%llu %llu\n", quotient[0], quotient[1]);
    \\
    \\    v4sf f = { 1, -2, 3.5f, 0 }, g = { 4, 8, -1, 0 };
    \\    showf("f", f * g - f / 2 + scale);
    \\    showf("fneg", -f);
    \\    show("fne", f != f * g);
    \\    show("fle", f <= g);
    \\    float zero = 0.0f;
    \\    v4sf nans = { zero / zero, 1, 2, zero / zero };
    \\    show("nan", nans != nans);
    \\    show("naneq", nans == nans);
    \\    showf("many", many(f, 1, g, f, g, f, g, f, g, f, 2.0, g));
    \\    v2df dd = { 1.25, -3 };
    \\    dd = dd * dd + 1;
    \\    printf("%g %g\n", dd[0], dd[1]);
    \\
    \\    __m64 n = narrow((__m64){ 3, -4 }, (__m64){ 5, 6 });
    \\    printf("%d %d %lld\n", n[0], n[1], (long long)n);
    \\    __m128i made = make(2, 1);
    \\    char raw[32] = { 0 };
    \\    raw[1] = 7;
    \\    raw[9] = 9;
    \\    __m128i loaded = load((__m128i_u const *)(raw + 1));
    \\    printf("%lld %lld %lld %lld\n", made[0], made[1], loaded[0], loaded[1]);
    \\    show("cast", (v4si)made);
    \\    printf("size %zu %zu %zu %zu %zu\n", sizeof(v4si), sizeof(__m64), sizeof(v8si), __alignof__(v4si), sizeof pairs);
    \\    return 0;
    \\}
    \\
;

const library =
    \\typedef int v4si __attribute__((vector_size(16)));
    \\typedef float v4sf __attribute__((vector_size(16)));
    \\typedef int v2si __attribute__((vector_size(8)));
    \\typedef float v2sf __attribute__((vector_size(8)));
    \\typedef double v2df __attribute__((vector_size(16)));
    \\v4si add4(v4si a, v4si b) { return a + b; }
    \\v2si add2(v2si a, v2si b) { return a + b; }
    \\v2sf mul2(v2sf a, v2sf b) { return a * b; }
    \\v4sf many(v4sf a, int n, v4sf b, v4sf c, v4sf d, v4sf e, v4sf f, v4sf g, v4sf h, double x, v4sf i, long m, v4sf j) {
    \\    return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7 + h * 8 + i * 9 + j * 10 + (float)(n + x + m);
    \\}
    \\v2df scaled(double k, v2df v, int n) { return v * k + n; }
    \\
;

const caller =
    \\typedef int v4si __attribute__((vector_size(16)));
    \\typedef float v4sf __attribute__((vector_size(16)));
    \\typedef int v2si __attribute__((vector_size(8)));
    \\typedef float v2sf __attribute__((vector_size(8)));
    \\typedef double v2df __attribute__((vector_size(16)));
    \\int printf(const char *format, ...);
    \\v4si add4(v4si a, v4si b);
    \\v2si add2(v2si a, v2si b);
    \\v2sf mul2(v2sf a, v2sf b);
    \\v4sf many(v4sf a, int n, v4sf b, v4sf c, v4sf d, v4sf e, v4sf f, v4sf g, v4sf h, double x, v4sf i, long m, v4sf j);
    \\v2df scaled(double k, v2df v, int n);
    \\int main(void) {
    \\    v4si s = add4((v4si){ 1, 2, 3, 4 }, (v4si){ 10, 20, 30, 40 });
    \\    v2si t = add2((v2si){ 5, 6 }, (v2si){ 7, 8 });
    \\    v2sf u = mul2((v2sf){ 1.5f, 2 }, (v2sf){ 4, 8 });
    \\    v4sf a = { 1, 2, 3, 4 };
    \\    v4sf r = many(a, 1, a * 2, a * 3, a * 4, a * 5, a * 6, a * 7, a * 8, 2.0, a * 9, 3, a * 10);
    \\    v2df w = scaled(3.0, (v2df){ 1, 2 }, 4);
    \\    printf("%d %d %d %d %d %d %g %g ", s[0], s[1], s[2], s[3], t[0], t[1], u[0], u[1]);
    \\    printf("%g %g %g %g %g %g\n", r[0], r[1], r[2], r[3], w[0], w[1]);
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

const Build = struct {
    arena: std.mem.Allocator,
    root: []const u8,

    fn file(self: Build, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.root, name });
    }

    fn write(self: Build, name: []const u8, bytes: []const u8) ![]const u8 {
        const path = try self.file(name);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn ours(self: Build, name: []const u8, source: []const u8, level: u8) ![]const u8 {
        const result = try crucible.compile(gpa, self.arena, std.testing.io, name, source, .{}, .{ .optimization = level });
        switch (result) {
            .object => |bytes| return self.write(try std.fmt.allocPrint(self.arena, "{s}.{d}.o", .{ name, level }), bytes),
            .failed => |diagnostic| {
                std.debug.print("{d}: {s}\n", .{ diagnostic.line, diagnostic.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    fn theirs(self: Build, name: []const u8, source: []const u8) ![]const u8 {
        const path = try self.write(name, source);
        const object = try std.fmt.allocPrint(self.arena, "{s}.system.o", .{path});
        _ = try run(self.arena, &.{ "cc", "-w", "-O2", "-c", path, "-o", object });
        return object;
    }

    fn linked(self: Build, name: []const u8, objects: []const []const u8) ![]const u8 {
        const binary = try self.file(name);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.arena, "cc");
        try argv.appendSlice(self.arena, objects);
        try argv.appendSlice(self.arena, &.{ "-o", binary });
        _ = try run(self.arena, argv.items);
        return run(self.arena, &.{binary});
    }
};

test "vector extensions behave as with the system compiler" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const build = Build{ .arena = arena, .root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] }) };

    const expected = try build.linked("reference", &.{try build.theirs("program.c", program)});
    const library_object = try build.theirs("library.c", library);
    const caller_object = try build.theirs("caller.c", caller);
    const exchanged = try build.linked("system", &.{ library_object, caller_object });

    for ([_]u8{ 0, 2 }) |level| {
        try std.testing.expectEqualStrings(expected, try build.linked("ours", &.{try build.ours("program.c", program, level)}));
        const called = try build.linked("callee", &.{ try build.ours("library.c", library, level), caller_object });
        try std.testing.expectEqualStrings(exchanged, called);
        const calling = try build.linked("caller", &.{ library_object, try build.ours("caller.c", caller, level) });
        try std.testing.expectEqualStrings(exchanged, calling);
    }
}

test "vector misuse and unsupported forms are diagnosed" {
    const prefix = "typedef int v4si __attribute__((vector_size(16)));\n";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "typedef int bad __attribute__((vector_size(12)));\n", "power of two" },
        .{ "typedef int bad __attribute__((vector_size(4 * sizeof(int))));\n", "not supported yet" },
        .{ "struct s { int a; }; typedef struct s bad __attribute__((vector_size(16)));\n", "integers or floating point" },
        .{ prefix ++ "int f(v4si v) { if (v) return 1; return 0; }\n", "condition" },
        .{ prefix ++ "int f(v4si v) { return v; }\n", "same size" },
        .{ prefix ++ "typedef short v8hi __attribute__((vector_size(16)));\nv4si f(v4si a, v8hi b) { return a + b; }\n", "shape" },
        .{ "typedef int w __attribute__((vector_size(64)));\nint f(w *p) { w v = *p; return v[0]; }\n", "8, 16 or 32 bytes" },
        .{ prefix ++ "struct s { v4si v; }; struct s g(void); int f(void) { return g().v[0]; }\n", "passed by value" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "bad.c", entry[0], .{}, .{ .emit = .ir });
        switch (result) {
            .object => {
                std.debug.print("accepted: {s}\n", .{entry[0]});
                return error.TestUnexpectedResult;
            },
            .failed => |diagnostic| {
                if (std.mem.indexOf(u8, diagnostic.message, entry[1]) == null) {
                    std.debug.print("expected '{s}', got '{s}'\n", .{ entry[1], diagnostic.message });
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
}
