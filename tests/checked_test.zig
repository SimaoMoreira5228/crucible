const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

test "checked overflow emits trapping arithmetic and verifies cached equivalence" {
    const source =
        \\long add(long a, long b) { return a + b; }
        \\unsigned sub(unsigned a, unsigned b) { return a - b; }
        \\long mul(long a, long b) { return a * b; }
        \\long *advance(long *p, long i) { return p + i; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const checked_result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "checked.c",
        source,
        .{},
        .{ .emit = .ir, .check_overflow = true },
    );
    const checked_ir = switch (checked_result) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, checked_ir, "add.trap.s") != null);
    try std.testing.expect(std.mem.indexOf(u8, checked_ir, "sub.trap.u") != null);
    try std.testing.expect(std.mem.indexOf(u8, checked_ir, "mul.trap.s") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, checked_ir, ".trap."));

    var plain_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plain_arena.deinit();
    const plain_result = try crucible.compile(
        gpa,
        plain_arena.allocator(),
        std.testing.io,
        "checked.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const plain_ir = switch (plain_result) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain_ir, ".trap."));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "checked.h",
        .data = "long header_add(long a, long b) { return a + b; }\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var capsule_cache = crucible.CapsuleCache.init(gpa, std.testing.io);
    defer capsule_cache.deinit();
    var semantic_cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer semantic_cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{
        .directories = &directories,
        .preprocessor_cache = &capsule_cache,
    };
    const include_source =
        \\#include <checked.h>
        \\long use(long x) { return header_add(x, 1); }
        \\
    ;
    var cached_arena: std.heap.ArenaAllocator = .init(gpa);
    defer cached_arena.deinit();
    const cached = try crucible.compile(
        gpa,
        cached_arena.allocator(),
        std.testing.io,
        "checked_cache.c",
        include_source,
        options,
        .{ .emit = .ir, .check_overflow = true, .semantic_cache = &semantic_cache },
    );
    const cached_ir = switch (cached) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "checked_cache.c",
        include_source,
        .{ .directories = &directories },
        .{ .emit = .ir, .check_overflow = true },
    );
    const clean_ir = switch (clean) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings(clean_ir, cached_ir);
    try std.testing.expect(std.mem.indexOf(u8, cached_ir, "add.trap.s") != null);

    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "checked_cache.c",
        include_source,
        options,
        .{
            .emit = .ir,
            .check_overflow = true,
            .semantic_cache = &semantic_cache,
            .verify_capsules = true,
        },
    );
    const verified_ir = switch (verified) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
}

test "checked bounds trap static, annotated, and array parameters" {
    const source =
        \\long static_index(long i) {
        \\  long values[4] = {1, 2, 3, 4};
        \\  return values[i];
        \\}
        \\long annotated([[ingot::bounds(4)]] long *values, long i) {
        \\  return values[i];
        \\}
        \\long array_param(long values[4], long i) {
        \\  return values[i];
        \\}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const checked = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "bounds.c",
        source,
        .{},
        .{ .emit = .ir, .check_bounds = true },
    );
    const checked_ir = switch (checked) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("bounds compile failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, checked_ir, "check.bounds"));
    try std.testing.expect(std.mem.indexOf(u8, checked_ir, "trap 2") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, checked_ir, "check.null"));

    var plain_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plain_arena.deinit();
    const plain = try crucible.compile(
        gpa,
        plain_arena.allocator(),
        std.testing.io,
        "bounds.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    const plain_ir = switch (plain) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain_ir, "check.bounds"));

    var failed_arena: std.heap.ArenaAllocator = .init(gpa);
    defer failed_arena.deinit();
    const failed = try crucible.compile(
        gpa,
        failed_arena.allocator(),
        std.testing.io,
        "bounds_fail.c",
        "long unannotated(long *values, long i) { return values[i]; }\n",
        .{},
        .{ .emit = .ir, .check_bounds = true },
    );
    switch (failed) {
        .object => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "bounds check requires") != null);
        },
    }
}

test "checked null traps pointer dereferences and indirect calls" {
    const source =
        \\int read(int *p) { return *p; }
        \\void write(int *p) { *p = 3; }
        \\int call(int (*fn)(void)) { return fn(); }
        \\int local(void) { int x = 1; return x; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const checked = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "null.c",
        source,
        .{},
        .{ .emit = .ir, .check_null = true },
    );
    const checked_ir = switch (checked) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, checked_ir, "check.null"));
    try std.testing.expect(std.mem.indexOf(u8, checked_ir, "trap 3") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, checked_ir, "check.bounds"));

    var combined_arena: std.heap.ArenaAllocator = .init(gpa);
    defer combined_arena.deinit();
    const combined = try crucible.compile(
        gpa,
        combined_arena.allocator(),
        std.testing.io,
        "combined.c",
        "long mix(long x, int *p, int i) { long a[2] = {x, x}; return a[i] + *p + x; }\n",
        .{},
        .{ .emit = .ir, .check_overflow = true, .check_bounds = true, .check_null = true },
    );
    const combined_ir = switch (combined) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, combined_ir, "check.bounds") != null);
    try std.testing.expect(std.mem.indexOf(u8, combined_ir, "check.null") != null);
    try std.testing.expect(std.mem.indexOf(u8, combined_ir, "add.trap.s") != null);
}

test "persistent semantic cache preserves bounds annotations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bounds.h",
        .data =
        \\int read_first([[ingot::bounds(2)]] int *values) {
        \\  return values[0] + *values;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <bounds.h>\nint entry([[ingot::bounds(2)]] int *p) { return read_first(p); }\n";
    const settings = crucible.Settings{
        .emit = .ir,
        .check_bounds = true,
        .check_null = true,
        .verify_capsules = true,
    };

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var warned = settings;
        warned.verify_capsules = false;
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "first.c",
            source,
            options,
            .{ .emit = .ir, .check_bounds = true, .check_null = true, .semantic_cache = &cache },
        );
        const first_ir = switch (first) {
            .object => |bytes| bytes,
            .failed => return error.TestUnexpectedResult,
        };
        try std.testing.expect(std.mem.indexOf(u8, first_ir, "check.bounds") != null);

        var verified_arena: std.heap.ArenaAllocator = .init(gpa);
        defer verified_arena.deinit();
        var verified_settings = settings;
        verified_settings.semantic_cache = &cache;
        const verified = try crucible.compile(
            gpa,
            verified_arena.allocator(),
            std.testing.io,
            "first.c",
            source,
            options,
            verified_settings,
        );
        const verified_ir = switch (verified) {
            .object => |bytes| bytes,
            .failed => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqualStrings(first_ir, verified_ir);
    }
    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "first.c",
        source,
        options,
        .{ .emit = .ir, .check_bounds = true, .check_null = true },
    );
    const clean_ir = switch (clean) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
    defer cache.deinit();
    var second_arena: std.heap.ArenaAllocator = .init(gpa);
    defer second_arena.deinit();
    var second_settings = settings;
    second_settings.semantic_cache = &cache;
    const second = try crucible.compile(
        gpa,
        second_arena.allocator(),
        std.testing.io,
        "first.c",
        source,
        options,
        second_settings,
    );
    const second_ir = switch (second) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings(clean_ir, second_ir);
    try std.testing.expect(cache.stats().hits > 0);
}

test "checked flags invalidate deferred validation cache" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "deferred.h",
        .data = "static inline int deferred_bad(int *p, int i) { return p[i]; }\n",
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var semantic_cache = crucible.SemanticCache.init(gpa, std.testing.io);
    defer semantic_cache.deinit();
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <deferred.h>\nint entry(void) { return 0; }\n";

    var plain_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plain_arena.deinit();
    const plain = try crucible.compile(
        gpa,
        plain_arena.allocator(),
        std.testing.io,
        "deferred.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &semantic_cache },
    );
    try std.testing.expect(plain == .object);

    var checked_arena: std.heap.ArenaAllocator = .init(gpa);
    defer checked_arena.deinit();
    const checked = try crucible.compile(
        gpa,
        checked_arena.allocator(),
        std.testing.io,
        "deferred.c",
        source,
        options,
        .{ .emit = .ir, .check_bounds = true, .semantic_cache = &semantic_cache },
    );
    switch (checked) {
        .object => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "bounds check requires") != null);
        },
    }

    var rejected_arena: std.heap.ArenaAllocator = .init(gpa);
    defer rejected_arena.deinit();
    const rejected = try crucible.compile(
        gpa,
        rejected_arena.allocator(),
        std.testing.io,
        "bad_bounds.c",
        "[[ingot::bounds(2)]] int variable;\n",
        .{},
        .{ .emit = .ir },
    );
    switch (rejected) {
        .object => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "applies only to parameters") != null);
        },
    }
}

test "__builtin_trap survives optimization where __builtin_unreachable does not" {
    const source =
        \\int guarded(int x) { if (x > 5) __builtin_trap(); return x; }
        \\int assumed(int x) { if (x > 5) __builtin_unreachable(); return x; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "trap.c",
        source,
        .{},
        .{ .emit = .ir, .optimization = 2 },
    );
    const ir = switch (result) {
        .object => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ir, "trap 4"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ir, "icmp."));
}
