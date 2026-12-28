const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn expectObject(result: crucible.Result) ![]const u8 {
    return switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("compile failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
}

fn toolAvailable(arena: std.mem.Allocator, name: []const u8) bool {
    const result = std.process.run(arena, std.testing.io, .{ .argv = &.{ name, "--version" } }) catch return false;
    return result.term.success();
}

fn expectCommand(arena: std.mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{ argv[0], result.term, result.stdout, result.stderr });
        return error.ToolFailed;
    }
}

fn writeText(arena: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    _ = arena;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
}

fn compileCrucibleObject(
    arena: std.mem.Allocator,
    root: []const u8,
    source: []const u8,
    source_path: []const u8,
    object_path: []const u8,
    settings: crucible.Settings,
) !void {
    const directories = [_][]const u8{root};
    const result = try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        source_path,
        source,
        .{ .directories = &directories },
        settings,
    );
    try writeText(arena, object_path, try expectObject(result));
}

fn compileSystemObject(
    arena: std.mem.Allocator,
    tool: []const u8,
    root: []const u8,
    source_path: []const u8,
    object_path: []const u8,
) !void {
    const args = [_][]const u8{
        tool, "-std=c11", "-O2", "-I", root, "-c", source_path, "-o", object_path,
    };
    try expectCommand(arena, &args);
}

fn linkAndRun(
    arena: std.mem.Allocator,
    tool: []const u8,
    object_a: []const u8,
    object_b: []const u8,
    executable: []const u8,
) !void {
    const args = [_][]const u8{ tool, "-O2", object_a, object_b, "-o", executable };
    try expectCommand(arena, &args);
    try expectCommand(arena, &.{executable});
}

const abi_header =
    \\typedef struct { long a; long b; } pair_ll;
    \\typedef struct { long a; long b; long c; } triple_l;
    \\typedef struct { double x; long y; } pair_dl;
    \\typedef struct { int x; double y; } pair_id;
    \\long cross_add(long a, long b);
    \\pair_ll cross_pair(pair_ll p, long scale);
    \\triple_l cross_triple(triple_l p, long delta);
    \\pair_dl cross_mixed(pair_dl p, double scale);
    \\pair_id cross_swap(pair_id p);
    \\double cross_float(double a, float b, double c);
    \\long cross_apply(long (*fn)(long, long), long a, long b);
    \\long cross_sum(int count, ...);
    \\extern _Thread_local long cross_tls;
    \\long cross_tls_add(long x);
    \\__attribute__((weak)) long cross_weak(void);
    \\typedef struct {} none;
    \\none cross_nothing(none n, long *seen, long value);
    \\long cross_wide(long a, long b, long c, long d, long e, __int128 w, long z);
    \\long cross_wide_after(long a, long b, long c, long d, long e, long f, long g, __int128 w, long z);
    \\long cross_wide_sum(int skipped, ...);
    \\struct wide_text { char c[75]; };
    \\struct table { long i[512]; };
    \\struct __attribute__((aligned(32))) quad { double a, b, c, d; };
    \\long cross_blocks(long a, struct wide_text x, struct table t, struct wide_text y, long z);
    \\long cross_quad_sum(int skipped, ...);
    \\
;

const crucible_abi_provider =
    \\#include <abi.h>
    \\long cross_add(long a, long b) { return a + b; }
    \\pair_ll cross_pair(pair_ll p, long scale) {
    \\    pair_ll result = {p.a * scale + 1, p.b - scale};
    \\    return result;
    \\}
    \\triple_l cross_triple(triple_l p, long delta) {
    \\    triple_l result = {p.a + delta, p.b + 2 * delta, p.c + 3 * delta};
    \\    return result;
    \\}
    \\pair_dl cross_mixed(pair_dl p, double scale) {
    \\    pair_dl result = {p.x * scale, p.y + (long)scale};
    \\    return result;
    \\}
    \\pair_id cross_swap(pair_id p) {
    \\    pair_id result = {p.x + 1, p.y + 0.5};
    \\    return result;
    \\}
    \\double cross_float(double a, float b, double c) { return a + (double)b + c; }
    \\long cross_apply(long (*fn)(long, long), long a, long b) { return fn(a, b); }
    \\long cross_sum(int count, ...) {
    \\    __builtin_va_list args;
    \\    __builtin_va_start(args, count);
    \\    long total = 0;
    \\    for (int index = 0; index < count; index++) total += __builtin_va_arg(args, long);
    \\    __builtin_va_end(args);
    \\    return total;
    \\}
    \\_Thread_local long cross_tls = 5;
    \\long cross_tls_add(long x) {
    \\    cross_tls += x;
    \\    return cross_tls;
    \\}
    \\__attribute__((weak)) long cross_weak(void) { return 13; }
    \\none cross_nothing(none n, long *seen, long value) { *seen = value; return n; }
    \\long cross_wide(long a, long b, long c, long d, long e, __int128 w, long z) {
    \\    return a + e + (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\long cross_wide_after(long a, long b, long c, long d, long e, long f, long g, __int128 w, long z) {
    \\    return a + g + (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\long cross_blocks(long a, struct wide_text x, struct table t, struct wide_text y, long z) {
    \\    long s = a + 1000 * z + t.i[100] + t.i[511];
    \\    for (int i = 0; i < 75; i++) s = s * 3 + x.c[i] + 7 * y.c[i];
    \\    x.c[0]++;
    \\    return s;
    \\}
    \\long cross_quad_sum(int skipped, ...) {
    \\    __builtin_va_list args;
    \\    __builtin_va_start(args, skipped);
    \\    for (int index = 0; index < skipped; index++) (void)__builtin_va_arg(args, double);
    \\    struct quad q = __builtin_va_arg(args, struct quad);
    \\    long z = __builtin_va_arg(args, long);
    \\    __builtin_va_end(args);
    \\    return (long)(q.a + 10 * q.b + 100 * q.c + 1000 * q.d) + 100000 * z;
    \\}
    \\long cross_wide_sum(int skipped, ...) {
    \\    __builtin_va_list args;
    \\    __builtin_va_start(args, skipped);
    \\    for (int index = 0; index < skipped; index++) (void)__builtin_va_arg(args, long);
    \\    __int128 w = __builtin_va_arg(args, __int128);
    \\    long z = __builtin_va_arg(args, long);
    \\    __builtin_va_end(args);
    \\    return (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\
;

const system_abi_provider =
    \\#include <stdarg.h>
    \\#include <abi.h>
    \\long cross_add(long a, long b) { return a + b; }
    \\pair_ll cross_pair(pair_ll p, long scale) {
    \\    pair_ll result = {p.a * scale + 1, p.b - scale};
    \\    return result;
    \\}
    \\triple_l cross_triple(triple_l p, long delta) {
    \\    triple_l result = {p.a + delta, p.b + 2 * delta, p.c + 3 * delta};
    \\    return result;
    \\}
    \\pair_dl cross_mixed(pair_dl p, double scale) {
    \\    pair_dl result = {p.x * scale, p.y + (long)scale};
    \\    return result;
    \\}
    \\pair_id cross_swap(pair_id p) {
    \\    pair_id result = {p.x + 1, p.y + 0.5};
    \\    return result;
    \\}
    \\double cross_float(double a, float b, double c) { return a + (double)b + c; }
    \\long cross_apply(long (*fn)(long, long), long a, long b) { return fn(a, b); }
    \\long cross_sum(int count, ...) {
    \\    va_list args;
    \\    va_start(args, count);
    \\    long total = 0;
    \\    for (int index = 0; index < count; index++) total += va_arg(args, long);
    \\    va_end(args);
    \\    return total;
    \\}
    \\_Thread_local long cross_tls = 5;
    \\long cross_tls_add(long x) {
    \\    cross_tls += x;
    \\    return cross_tls;
    \\}
    \\__attribute__((weak)) long cross_weak(void) { return 13; }
    \\none cross_nothing(none n, long *seen, long value) { *seen = value; return n; }
    \\long cross_wide(long a, long b, long c, long d, long e, __int128 w, long z) {
    \\    return a + e + (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\long cross_wide_after(long a, long b, long c, long d, long e, long f, long g, __int128 w, long z) {
    \\    return a + g + (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\long cross_blocks(long a, struct wide_text x, struct table t, struct wide_text y, long z) {
    \\    long s = a + 1000 * z + t.i[100] + t.i[511];
    \\    for (int i = 0; i < 75; i++) s = s * 3 + x.c[i] + 7 * y.c[i];
    \\    x.c[0]++;
    \\    return s;
    \\}
    \\long cross_quad_sum(int skipped, ...) {
    \\    __builtin_va_list args;
    \\    __builtin_va_start(args, skipped);
    \\    for (int index = 0; index < skipped; index++) (void)__builtin_va_arg(args, double);
    \\    struct quad q = __builtin_va_arg(args, struct quad);
    \\    long z = __builtin_va_arg(args, long);
    \\    __builtin_va_end(args);
    \\    return (long)(q.a + 10 * q.b + 100 * q.c + 1000 * q.d) + 100000 * z;
    \\}
    \\long cross_wide_sum(int skipped, ...) {
    \\    __builtin_va_list args;
    \\    __builtin_va_start(args, skipped);
    \\    for (int index = 0; index < skipped; index++) (void)__builtin_va_arg(args, long);
    \\    __int128 w = __builtin_va_arg(args, __int128);
    \\    long z = __builtin_va_arg(args, long);
    \\    __builtin_va_end(args);
    \\    return (long)w + 3 * (long)(w >> 64) + 7 * z;
    \\}
    \\
;

const abi_caller =
    \\#include <abi.h>
    \\static long host_callback(long a, long b) { return a * 3 + b; }
    \\int main(void) {
    \\    if (cross_add(20, 22) != 42) return 1;
    \\    pair_ll p = {7, 11};
    \\    pair_ll q = cross_pair(p, 3);
    \\    if (q.a != 22 || q.b != 8) return 2;
    \\    triple_l t = {1, 2, 3};
    \\    triple_l u = cross_triple(t, 4);
    \\    if (u.a != 5 || u.b != 10 || u.c != 15) return 3;
    \\    pair_dl d = {2.5, 7};
    \\    pair_dl e = cross_mixed(d, 2.0);
    \\    if (e.x != 5.0 || e.y != 9) return 4;
    \\    pair_id i = {3, 1.5};
    \\    pair_id j = cross_swap(i);
    \\    if (j.x != 4 || j.y != 2.0) return 5;
    \\    if (cross_float(1.5, 2.25f, 0.25) != 4.0) return 6;
    \\    if (cross_apply(host_callback, 5, 7) != 22) return 7;
    \\    if (cross_sum(4, 10L, 20L, 30L, 40L) != 100) return 8;
    \\    if (cross_tls_add(3) != 8 || cross_tls_add(2) != 10 || cross_tls != 10) return 9;
    \\    if (cross_weak() != 13) return 10;
    \\    none n;
    \\    long seen = 0;
    \\    cross_nothing(n, &seen, 6);
    \\    if (seen != 6) return 11;
    \\    __int128 w = ((__int128)22 << 64) | 11;
    \\    if (cross_wide(1, 2, 3, 4, 5, w, 9) != 146) return 12;
    \\    if (cross_wide_after(1, 2, 3, 4, 5, 6, 7, w, 9) != 148) return 13;
    \\    if (cross_wide_sum(0, w, 9L) != 140) return 14;
    \\    if (cross_wide_sum(3, 0L, 0L, 0L, w, 9L) != 140) return 15;
    \\    if (cross_wide_sum(4, 0L, 0L, 0L, 0L, w, 9L) != 140) return 16;
    \\    if (cross_wide_sum(6, 0L, 0L, 0L, 0L, 0L, 0L, w, 9L) != 140) return 17;
    \\    struct wide_text x, y;
    \\    struct table rows;
    \\    for (int i = 0; i < 75; i++) x.c[i] = i, y.c[i] = 75 - i;
    \\    for (int i = 0; i < 512; i++) rows.i[i] = 3 * i;
    \\    long expected = 5 + 1000 * 9 + 300 + 1533;
    \\    for (int i = 0; i < 75; i++) expected = expected * 3 + x.c[i] + 7 * y.c[i];
    \\    if (cross_blocks(5, x, rows, y, 9) != expected || x.c[0] != 0) return 18;
    \\    struct quad four = {1, 2, 3, 4};
    \\    if (cross_quad_sum(0, four, 6L) != 604321) return 19;
    \\    if (cross_quad_sum(9, 0., 0., 0., 0., 0., 0., 0., 0., 0., four, 6L) != 604321) return 20;
    \\    if (cross_quad_sum(10, 0., 0., 0., 0., 0., 0., 0., 0., 0., 0., four, 6L) != 604321) return 21;
    \\    return 0;
    \\}
    \\
;

test "cross-tool ABI conformance with GCC and Clang objects in both directions" {
    try std.testing.expectEqual(@as(u32, 2), crucible.api_abi_version);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try writeText(arena, try std.fs.path.join(arena, &.{ root, "abi.h" }), abi_header);
    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        for ([_]u8{ 0, 2 }) |optimization| {
            const suffix = try std.fmt.allocPrint(arena, "{s}-O{d}", .{ tool, optimization });
            const work = try std.fs.path.join(arena, &.{ root, suffix });
            try std.Io.Dir.cwd().createDirPath(std.testing.io, work);

            {
                const provider_object = try std.fs.path.join(arena, &.{ work, "crucible_provider.o" });
                const caller_source = try std.fs.path.join(arena, &.{ work, "system_caller.c" });
                const caller_object = try std.fs.path.join(arena, &.{ work, "system_caller.o" });
                const executable = try std.fs.path.join(arena, &.{ work, "crucible_callee" });
                try compileCrucibleObject(
                    arena,
                    root,
                    crucible_abi_provider,
                    "crucible_provider.c",
                    provider_object,
                    .{ .optimization = optimization },
                );
                try writeText(arena, caller_source, abi_caller);
                try compileSystemObject(arena, tool, root, caller_source, caller_object);
                try linkAndRun(arena, tool, provider_object, caller_object, executable);
            }
            {
                const provider_source = try std.fs.path.join(arena, &.{ work, "system_provider.c" });
                const provider_object = try std.fs.path.join(arena, &.{ work, "system_provider.o" });
                const caller_object = try std.fs.path.join(arena, &.{ work, "crucible_caller.o" });
                const executable = try std.fs.path.join(arena, &.{ work, "crucible_caller" });
                try writeText(arena, provider_source, system_abi_provider);
                try compileSystemObject(arena, tool, root, provider_source, provider_object);
                try compileCrucibleObject(
                    arena,
                    root,
                    abi_caller,
                    "crucible_caller.c",
                    caller_object,
                    .{ .optimization = optimization },
                );
                try linkAndRun(arena, tool, provider_object, caller_object, executable);
            }
            tested += 1;
        }
    }
    try std.testing.expect(tested > 0);
}

const checked_source =
    \\long checked_add(long a, long b) { return a + b; }
    \\long checked_sum([[ingot::bounds(4)]] long *values, long index) { return values[index]; }
    \\int checked_deref(int *p) { return *p; }
    \\
;

const checked_caller =
    \\long checked_add(long a, long b);
    \\long checked_sum(long *values, long index);
    \\int checked_deref(int *p);
    \\int main(void) {
    \\    long values[4] = {1, 2, 3, 4};
    \\    if (checked_add(20, 22) != 42) return 1;
    \\    if (checked_sum(values, 2) != 3) return 2;
    \\    if (checked_sum(values, 3) != 4) return 3;
    \\    int value = 9;
    \\    if (checked_deref(&value) != 9) return 4;
    \\    return 0;
    \\}
    \\
;

test "checked C object links across GCC and Clang callers" {
    const required = crucible.capability.check_overflow |
        crucible.capability.check_bounds |
        crucible.capability.check_null;
    try std.testing.expectEqual(required, crucible.capabilities() & required);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const provider_object = try std.fs.path.join(arena, &.{ work, "checked_provider.o" });
        const caller_source = try std.fs.path.join(arena, &.{ work, "checked_caller.c" });
        const caller_object = try std.fs.path.join(arena, &.{ work, "checked_caller.o" });
        const executable = try std.fs.path.join(arena, &.{ work, "checked_executable" });
        try compileCrucibleObject(
            arena,
            root,
            checked_source,
            "checked_provider.c",
            provider_object,
            .{ .optimization = 2, .check_overflow = true, .check_bounds = true, .check_null = true },
        );
        try writeText(arena, caller_source, checked_caller);
        try compileSystemObject(arena, tool, root, caller_source, caller_object);
        try linkAndRun(arena, tool, provider_object, caller_object, executable);
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}

const runtime_hook_provider =
    \\#pragma ingot gc_strategy cross load(cross_load when cross_hook_load) store(cross_store when cross_hook_store) poll(cross_poll)
    \\typedef struct node node;
    \\struct node { long value; };
    \\[[ingot::gc_ref]] node *cross_slot;
    \\extern long cross_hook_load;
    \\extern long cross_hook_store;
    \\void cross_poll(void);
    \\[[ingot::gc_ref]] node *cross_load(node **p);
    \\void cross_store(node **p, [[ingot::gc_ref]] node *v);
    \\[[ingot::gc_ref]] node *cross_roundtrip([[ingot::gc_ref]] node *p) {
    \\    cross_slot = p;
    \\    [[ingot::gc_ref]] node *q = cross_slot;
    \\    return q;
    \\}
    \\long cross_tick(long x);
    \\[[ingot::gc("cross")]] long cross_loop(long n) {
    \\    long sum = 0;
    \\    for (long i = 0; i < n; i++) sum += cross_tick(i);
    \\    return sum;
    \\}
    \\long cross_helper(long x) { return x + 1; }
    \\long cross_tail(long x) { [[ingot::tail]] return cross_helper(x); }
    \\long cross_secret([[ingot::secret]] long key) { return key ^ 0x5A; }
    \\
;

const runtime_hook_caller =
    \\typedef struct node node;
    \\struct node { long value; };
    \\long cross_hook_load = 1;
    \\long cross_hook_store = 1;
    \\long cross_load_calls = 0;
    \\long cross_store_calls = 0;
    \\long cross_poll_calls = 0;
    \\long cross_tick(long x) { return x; }
    \\void cross_poll(void) { cross_poll_calls++; }
    \\node *cross_load(node **p) {
    \\    cross_load_calls++;
    \\    return *p;
    \\}
    \\void cross_store(node **p, node *v) {
    \\    cross_store_calls++;
    \\    *p = v;
    \\}
    \\node *cross_roundtrip(node *p);
    \\long cross_loop(long n);
    \\long cross_tail(long x);
    \\long cross_secret(long key);
    \\int main(void) {
    \\    node item = {42};
    \\    node *result = cross_roundtrip(&item);
    \\    if (result != &item || result->value != 42) return 1;
    \\    if (cross_load_calls == 0 || cross_store_calls == 0) return 2;
    \\    if (cross_loop(10) != 45) return 3;
    \\    if (cross_poll_calls == 0) return 4;
    \\    if (cross_tail(9) != 10) return 5;
    \\    if (cross_secret(0x55) != 0x0F) return 6;
    \\    return 0;
    \\}
    \\
;

test "runtime hooks and INGOT attributes link across GCC and Clang objects" {
    const required = crucible.capability.musttail |
        crucible.capability.secret |
        crucible.capability.gc |
        crucible.capability.runtime_hooks;
    try std.testing.expectEqual(required, crucible.capabilities() & required);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const provider_object = try std.fs.path.join(arena, &.{ work, "hooks_provider.o" });
        const caller_source = try std.fs.path.join(arena, &.{ work, "hooks_caller.c" });
        const caller_object = try std.fs.path.join(arena, &.{ work, "hooks_caller.o" });
        const executable = try std.fs.path.join(arena, &.{ work, "hooks_executable" });
        try compileCrucibleObject(
            arena,
            root,
            runtime_hook_provider,
            "hooks_provider.c",
            provider_object,
            .{ .optimization = 2 },
        );
        try writeText(arena, caller_source, runtime_hook_caller);
        try compileSystemObject(arena, tool, root, caller_source, caller_object);
        try linkAndRun(arena, tool, provider_object, caller_object, executable);
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}

test "public JIT interface honors checked C and INGOT attributes" {
    const required = crucible.capability.jit |
        crucible.capability.check_overflow |
        crucible.capability.check_bounds |
        crucible.capability.check_null |
        crucible.capability.musttail;
    try std.testing.expectEqual(required, crucible.capabilities() & required);
    const source =
        \\long jit_helper(long x) { return x + 1; }
        \\long jit_tail(long x) { [[ingot::tail]] return jit_helper(x); }
        \\long jit_add(long a, long b) { return a + b; }
        \\long jit_sum([[ingot::bounds(4)]] long *values, long index) { return values[index]; }
    ;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const result = try crucible.compileJit(
        gpa,
        arena_state.allocator(),
        std.testing.io,
        "jit_extensions.c",
        source,
        .{},
        .{
            .optimization = 2,
            .check_overflow = true,
            .check_bounds = true,
            .check_null = true,
        },
    );
    const jit = switch (result) {
        .jit => |handle| handle,
        .failed => |diagnostic| {
            std.debug.print("jit compile failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
    defer jit.deinit();
    const tail_symbol = jit.lookup("jit_tail") orelse return error.TestUnexpectedResult;
    const tail: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(tail_symbol));
    try std.testing.expectEqual(@as(i64, 42), tail(41));
    const add_symbol = jit.lookup("jit_add") orelse return error.TestUnexpectedResult;
    const add: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(add_symbol));
    try std.testing.expectEqual(@as(i64, 42), add(20, 22));
    const sum_symbol = jit.lookup("jit_sum") orelse return error.TestUnexpectedResult;
    const sum: *const fn ([*]const i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(sum_symbol));
    const values = [_]i64{ 10, 20, 30, 40 };
    try std.testing.expectEqual(@as(i64, 40), sum(&values, 3));
}
