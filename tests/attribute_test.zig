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

test "musttail attributes lower direct and indirect tail calls" {
    const source =
        \\long target(long x) { return x + 1; }
        \\long direct(long x) { __attribute__((musttail)) return target(x); }
        \\long ingot_tail(long x) { [[ingot::tail]] return target(x); }
        \\long clang_tail(long x) { [[clang::musttail]] return target(x); }
        \\long indirect(long (*fn)(long), long x) { [[ingot::tail]] return fn(x); }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "tail.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const ir = try expectObject(result);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, ir, " tail "));

    var plain_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plain_arena.deinit();
    const plain = try crucible.compile(
        gpa,
        plain_arena.allocator(),
        std.testing.io,
        "tail.c",
        "long target(long x) { return x + 1; }\nlong direct(long x) { return target(x); }\n",
        .{},
        .{ .emit = .ir },
    );
    const plain_ir = try expectObject(plain);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain_ir, " tail "));
}

test "always_inline and noinline reach INGOT from any declaration" {
    const source =
        \\static __inline__ __attribute__((always_inline)) int forced(int x) { return x + 1; }
        \\static int declared(int x) __attribute__((__noinline__));
        \\static int declared(int x) { return x + 2; }
        \\__attribute__((noinline)) int written(int x) { return x + 3; }
        \\int plain(int x) { return forced(x) + declared(x) + written(x); }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(gpa, arena.allocator(), std.testing.io, "inline.c", source, .{}, .{ .emit = .ir });
    const ir = try expectObject(result);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ir, " inline(always) {"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, ir, " inline(never) {"));
}

test "musttail misuse produces conservative diagnostics" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "int f(int x) { [[ingot::tail]] return x; }\n", "musttail applies only to returning a function call" },
        .{ "int f(int x) { [[ingot::tail]] x++; return x; }\n", "musttail applies only to return statements" },
        .{ "[[ingot::tail]] int f(int x);\n", "musttail applies only to return statements" },
        .{ "long g(int x);\nint f(int x) { [[ingot::tail]] return g(x); }\n", "musttail call result type must match" },
        .{ "long g(long a, long b, long c, long d, long e, long f, long g, long h, long i);\nlong call(long x) { [[ingot::tail]] return g(1, 2, 3, 4, 5, 6, 7, 8, 9); }\n", "at most eight integer arguments" },
        .{ "long g(long a, ...);\nlong call(long x) { [[ingot::tail]] return g(x, 1); }\n", "variadic" },
        .{ "struct s { long x; };\nlong g(struct s x);\nlong call(struct s x) { [[ingot::tail]] return g(x); }\n", "musttail arguments must be scalar" },
        .{ "int call(int x) { [[ingot::tail]] return __builtin_popcount(x); }\n", "musttail does not support builtin calls" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad_tail.c",
            entry[0],
            .{},
            .{ .emit = .ir },
        );
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, entry[1]) != null);
            },
        }
    }
}

test "persistent semantic cache preserves tail attributes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tail.h",
        .data =
        \\long target(long x) { return x + 1; }
        \\long wrapper(long x) { [[ingot::tail]] return target(x); }
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <tail.h>\nlong entry(long x) { return wrapper(x); }\n";

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "tail_cache.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const first_ir = try expectObject(first);
        try std.testing.expect(std.mem.indexOf(u8, first_ir, " tail ") != null);
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "tail_cache.c",
        source,
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);

    var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
    defer cache.deinit();
    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "tail_cache.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
    try std.testing.expect(std.mem.indexOf(u8, verified_ir, " tail ") != null);
    try std.testing.expect(cache.stats().hits > 0);
}

test "preserve attributes lower direct and indirect calls" {
    const source =
        \\long none_add(long a, long b) __attribute__((preserve_none)) { return a + b; }
        \\long none_call(long x) { return none_add(x, 1); }
        \\long most_add(long a, long b) [[clang::preserve_most]] { return a + b; }
        \\long most_call(long x) { return most_add(x, 1); }
        \\typedef long (*op)(long, long) __attribute__((preserve_none));
        \\long use_pointer(op fn, long x) { return fn(x, 2); }
        \\long local_pointer(long x) {
        \\    long (*fn)(long, long) __attribute__((preserve_none)) = none_add;
        \\    return fn(x, 3);
        \\}
        \\long ingot_none(long x) [[ingot::preserve_none]] { return x + 1; }
        \\long gnu_most(long x) [[gnu::preserve_most]] { return x + 1; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "preserve.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const ir = try expectObject(result);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func preserve_none @none_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func preserve_most @most_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 preserve_none @none_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 preserve_most @most_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func preserve_none @ingot_none") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func preserve_most @gnu_most") != null);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, ir, "preserve_none"));

    var object_arena: std.heap.ArenaAllocator = .init(gpa);
    defer object_arena.deinit();
    const object = try crucible.compile(
        gpa,
        object_arena.allocator(),
        std.testing.io,
        "preserve.c",
        source,
        .{},
        .{},
    );
    const bytes = try expectObject(object);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x7fELF"));
}

test "preserve attributes produce conservative diagnostics" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "int value __attribute__((preserve_none));\n", "apply only to functions or function pointers" },
        .{ "__attribute__((preserve_none)) __attribute__((preserve_most)) int f(int x);\n", "conflicting preserve_none and preserve_most" },
        .{ "__attribute__((preserve_none)) int f(int x) { return x; }\nint f(int x) { return x; }\n", "conflicting calling conventions" },
        .{ "long f(long a, ...) __attribute__((preserve_none));\n", "do not support variadic" },
        .{ "struct s { long x; };\nlong f(struct s x) __attribute__((preserve_most));\n", "require scalar or pointer parameters" },
        .{ "struct s { long x; };\nstruct s f(int x) __attribute__((preserve_none));\n", "require a scalar or void result" },
        .{ "long f(long a, long b, long c, long d, long e, long f, long g) __attribute__((preserve_none));\n", "at most six integer arguments" },
        .{ "double f(double a, double b, double c, double d, double e, double f, double g, double h, double i) __attribute__((preserve_most));\n", "at most eight floating arguments" },
        .{ "__int128 f(int x) __attribute__((preserve_most));\n", "supported scalar result width" },
        .{ "long g(long x) __attribute__((preserve_none));\nlong f(long x) { [[ingot::tail]] return g(x); }\n", "musttail call convention must match" },
        .{ "long g(long x) __attribute__((preserve_most));\nlong f(long x) [[ingot::preserve_most]] { [[ingot::tail]] return g(x); }\n", "musttail does not support preserve_most" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad_preserve.c",
            entry[0],
            .{},
            .{ .emit = .ir },
        );
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, entry[1]) != null);
            },
        }
    }
}

test "preserve_none tail calls match enclosing convention" {
    const source =
        \\long target(long x) __attribute__((preserve_none)) { return x + 1; }
        \\long caller(long x) [[ingot::preserve_none]] { [[ingot::tail]] return target(x); }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "preserve_tail.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const ir = try expectObject(result);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 preserve_none tail @target") != null);
}

test "persistent semantic cache preserves preserve attributes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "preserve.h",
        .data =
        \\long target(long x) __attribute__((preserve_none)) { return x + 1; }
        \\long wrapper(long x) { return target(x); }
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <preserve.h>\nlong entry(long x) { return wrapper(x); }\n";

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "preserve_cache.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const first_ir = try expectObject(first);
        try std.testing.expect(std.mem.indexOf(u8, first_ir, "func preserve_none @target") != null);
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "preserve_cache.c",
        source,
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);

    var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
    defer cache.deinit();
    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "preserve_cache.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
    try std.testing.expect(std.mem.indexOf(u8, verified_ir, "func preserve_none @target") != null);
    try std.testing.expect(cache.stats().hits > 0);
}

test "preserve calls execute through the JIT" {
    const source =
        \\long sum_none(long n, long acc) __attribute__((preserve_none)) {
        \\    if (n == 0) return acc;
        \\    [[ingot::tail]] return sum_none(n - 1, acc + n);
        \\}
        \\long run_none(long n) { return sum_none(n, 0); }
        \\long diff_most(long a, long b) __attribute__((preserve_most)) { return a * 2 - b; }
        \\long run_most(long a, long b) { return diff_most(a, b); }
        \\typedef long (*op)(long, long) __attribute__((preserve_none));
        \\long run_indirect(op fn, long a, long b) { return fn(a, b); }
        \\long run_pointer(long a, long b) { return run_indirect(sum_none, a, b); }
    ;
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compileJit(
            gpa,
            arena.allocator(),
            std.testing.io,
            "preserve_jit.c",
            source,
            .{},
            .{ .optimization = optimization },
        );
        const jit = switch (result) {
            .jit => |handle| handle,
            .failed => |diagnostic| {
                std.debug.print("jit failed: {s}\n", .{diagnostic.message});
                return error.TestUnexpectedResult;
            },
        };
        defer jit.deinit();
        const run_none_symbol = jit.lookup("run_none") orelse return error.TestUnexpectedResult;
        const run_none: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(run_none_symbol));
        try std.testing.expectEqual(@as(i64, 5050), run_none(100));
        const run_most_symbol = jit.lookup("run_most") orelse return error.TestUnexpectedResult;
        const run_most: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(run_most_symbol));
        try std.testing.expectEqual(@as(i64, 42), run_most(25, 8));
        const run_pointer_symbol = jit.lookup("run_pointer") orelse return error.TestUnexpectedResult;
        const run_pointer: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(run_pointer_symbol));
        try std.testing.expectEqual(@as(i64, 60), run_pointer(10, 5));
    }
}
