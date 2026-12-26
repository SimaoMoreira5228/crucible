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
