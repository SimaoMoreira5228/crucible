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

test "secret annotations mark reads and parameters" {
    const source =
        \\[[ingot::secret]] long key[4];
        \\long get(long i) { return key[i] + 1; }
        \\long mix([[ingot::secret]] long a, long b) { return a ^ b; }
        \\long forward([[ingot::secret]] long k) { return mix(k, 3); }
        \\long local(long x) { [[ingot::secret]] long k = x; return k * 2; }
        \\long secret_array([[ingot::secret]] long values[2]) { return values[0]; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "secret.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const ir = try expectObject(result);
    try std.testing.expect(std.mem.indexOf(u8, ir, "secret load.i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, ": secret i64") != null);

    var object_arena: std.heap.ArenaAllocator = .init(gpa);
    defer object_arena.deinit();
    const object = try crucible.compile(
        gpa,
        object_arena.allocator(),
        std.testing.io,
        "secret.c",
        source,
        .{},
        .{},
    );
    const bytes = try expectObject(object);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x7fELF"));

    var jit_arena: std.heap.ArenaAllocator = .init(gpa);
    defer jit_arena.deinit();
    const jit_result = try crucible.compileJit(
        gpa,
        jit_arena.allocator(),
        std.testing.io,
        "secret_jit.c",
        "long mix([[ingot::secret]] long a, long b) { return a ^ b; }\nlong local(long x) { [[ingot::secret]] long k = x; return k * 2; }\n",
        .{},
        .{},
    );
    const jit = switch (jit_result) {
        .jit => |handle| handle,
        .failed => |diagnostic| {
            std.debug.print("jit failed: {s}\n", .{diagnostic.message});
            return error.TestUnexpectedResult;
        },
    };
    defer jit.deinit();
    const mix_symbol = jit.lookup("mix") orelse return error.TestUnexpectedResult;
    const mix: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(mix_symbol));
    try std.testing.expectEqual(@as(i64, 6), mix(5, 3));
    const local_symbol = jit.lookup("local") orelse return error.TestUnexpectedResult;
    const local: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(local_symbol));
    try std.testing.expectEqual(@as(i64, 42), local(21));
}

test "secret checker rejects timing leaks with source diagnostics" {
    const cases = [_]struct {
        []const u8,
        crucible.Settings,
        []const u8,
        u32,
    }{
        .{
            "long bad([[ingot::secret]] long k) {\n    if (k) return 1;\n    return 0;\n}\n",
            .{},
            "secret value decides a branch",
            2,
        },
        .{
            "[[ingot::secret]] long key[2];\nlong bad(long i) {\n    if (key[i]) return 1;\n    return 0;\n}\n",
            .{},
            "secret value decides a branch",
            3,
        },
        .{
            "long bad(long *p, [[ingot::secret]] long i) { return p[i]; }\n",
            .{},
            "secret value is used as an address",
            1,
        },
        .{
            "long bad(long a, [[ingot::secret]] long b) { return a / b; }\n",
            .{},
            "secret value is divided or is a divisor",
            1,
        },
        .{
            "long bad([[ingot::bounds(4)]] int *p, [[ingot::secret]] long i) { return p[i]; }\n",
            .{ .check_bounds = true },
            "secret value decides a trap",
            1,
        },
        .{
            "long bad([[ingot::secret]] long a, long b) { return a + b; }\n",
            .{ .check_overflow = true },
            "secret value decides a trap",
            1,
        },
        .{
            "long open(long x) { return x; }\nlong bad([[ingot::secret]] long k) { return open(k); }\n",
            .{},
            "secret value is passed to a parameter that is not secret",
            2,
        },
        .{
            "long get([[ingot::secret]] long k) { return k; }\nlong bad(void) {\n    [[ingot::secret]] long k = 1;\n    long r = get(k);\n    if (r) return 1;\n    return 0;\n}\n",
            .{},
            "secret value decides a branch",
            5,
        },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "secret.c",
            entry[0],
            .{},
            entry[1],
        );
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, entry[2]) != null);
                try std.testing.expectEqual(entry[3], diagnostic.line);
                try std.testing.expectEqualStrings("secret.c", diagnostic.path);
            },
        }
    }
}

test "secret placement diagnostics" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            "struct s { long x; };\n[[ingot::secret]] struct s value;\n",
            "ingot::secret applies only to scalar or array objects and parameters",
        },
        .{
            "[[ingot::secret]] long f(long x) { return x; }\n",
            "ingot::secret applies only to scalar or array objects and parameters",
        },
        .{
            "struct s { long x; };\nlong f([[ingot::secret]] struct s value);\n",
            "ingot::secret applies only to scalar or array objects and parameters",
        },
        .{
            "typedef long T;\nlong f(void) { return sizeof([[ingot::secret]] T); }\n",
            "ingot::secret applies only to declarations and parameters",
        },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad_secret.c",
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

test "persistent semantic cache preserves secret annotations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "secret_cache.h",
        .data =
        \\static inline long secret_mix([[ingot::secret]] long key, long value) {
        \\    return key ^ value;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <secret_cache.h>\nlong entry(long key, long value) { return secret_mix(key, value); }\n";

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "secret_cache.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const first_ir = try expectObject(first);
        try std.testing.expect(std.mem.indexOf(u8, first_ir, ": secret i64") != null);
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "secret_cache.c",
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
        "secret_cache.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
    try std.testing.expect(std.mem.indexOf(u8, verified_ir, ": secret i64") != null);
    try std.testing.expect(cache.stats().hits > 0);
}
