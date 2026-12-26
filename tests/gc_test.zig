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

fn compileIr(arena: std.mem.Allocator, source: []const u8, settings: crucible.Settings) ![]const u8 {
    const result = try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        "gc.c",
        source,
        .{},
        settings,
    );
    return expectObject(result);
}

test "gc strategy pragmas and gc_ref lower stack maps" {
    const source =
        \\#pragma ingot gc_strategy toy poll(toy_poll)
        \\typedef struct node node;
        \\struct node { long value; };
        \\[[ingot::gc_ref]] node *global_root;
        \\long sink([[ingot::gc_ref]] node *p, long x);
        \\long caller([[ingot::gc_ref]] node *p) {
        \\    long v = p->value;
        \\    long r = sink(p, v);
        \\    return p->value + r;
        \\}
        \\[[ingot::gc_ref]] node *identity([[ingot::gc_ref]] node *p) { return p; }
        \\long field([[ingot::gc_ref]] node *p) { return p->value; }
    ;
    for ([_]u8{ 0, 1 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "gc.c",
            source,
            .{},
            .{ .optimization = optimization },
        );
        const bytes = try expectObject(result);
        try std.testing.expect(std.mem.startsWith(u8, bytes, "\x7fELF"));
        try std.testing.expect(std.mem.indexOf(u8, bytes, "ingot_stackmaps") != null);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ir = try compileIr(arena.allocator(), source, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc \"toy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, ": ref") != null);

    var jit_arena: std.heap.ArenaAllocator = .init(gpa);
    defer jit_arena.deinit();
    const jit_result = try crucible.compileJit(
        gpa,
        jit_arena.allocator(),
        std.testing.io,
        "gc_jit.c",
        "#pragma ingot gc_strategy toy poll(toy_poll)\n[[ingot::gc_ref]] long *identity([[ingot::gc_ref]] long *p) { return p; }\nlong first([[ingot::gc_ref]] long *p) { return p[0]; }\n",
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
    const identity_symbol = jit.lookup("identity") orelse return error.TestUnexpectedResult;
    const identity: *const fn (usize) callconv(.c) usize = @ptrCast(@alignCast(identity_symbol));
    var value: i64 = 1234;
    const address: usize = @intFromPtr(&value);
    try std.testing.expectEqual(address, identity(address));
    const first_symbol = jit.lookup("first") orelse return error.TestUnexpectedResult;
    const first: *const fn (usize) callconv(.c) i64 = @ptrCast(@alignCast(first_symbol));
    try std.testing.expectEqual(@as(i64, 1234), first(address));
}

test "gc barriers lower for strategies with load and store hooks" {
    const moving =
        \\#pragma ingot gc_strategy moving load(toy_load when toy_load_flag) store(toy_store, toy_store_flag) poll(toy_poll)
        \\typedef struct node node;
        \\struct node { long value; };
        \\[[ingot::gc_ref]] node *slot;
        \\void toy_poll(void);
        \\long toy_load_flag;
        \\long toy_store_flag;
        \\[[ingot::gc_ref]] node *toy_load(node **p);
        \\void toy_store(node **p, [[ingot::gc_ref]] node *v);
        \\[[ingot::gc_ref]] node *roundtrip([[ingot::gc_ref]] node *p) {
        \\    slot = p;
        \\    [[ingot::gc_ref]] node *q = slot;
        \\    return q;
        \\}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ir = try compileIr(arena.allocator(), moving, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc.load_ref") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc.store_ref") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc \"moving\"") != null);

    var object_arena: std.heap.ArenaAllocator = .init(gpa);
    defer object_arena.deinit();
    const object = try crucible.compile(
        gpa,
        object_arena.allocator(),
        std.testing.io,
        "gc_barrier.c",
        moving,
        .{},
        .{},
    );
    const bytes = try expectObject(object);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x7fELF"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "ingot_stackmaps") != null);

    const plain =
        \\#pragma ingot gc_strategy plain
        \\typedef struct node node;
        \\[[ingot::gc_ref]] node *slot;
        \\[[ingot::gc_ref]] node *roundtrip([[ingot::gc_ref]] node *p) {
        \\    slot = p;
        \\    [[ingot::gc_ref]] node *q = slot;
        \\    return q;
        \\}
    ;
    var plain_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plain_arena.deinit();
    const plain_ir = try compileIr(plain_arena.allocator(), plain, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, plain_ir, "gc.load_ref") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_ir, "gc.store_ref") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_ir, "gc \"plain\"") != null);
}

test "gc strategy attributes select between declared strategies" {
    const source =
        \\#pragma ingot gc_strategy one
        \\#pragma ingot gc_strategy two
        \\typedef struct node node;
        \\struct node { long value; };
        \\[[ingot::gc(two)]] [[ingot::gc_ref]] node *pick([[ingot::gc_ref]] node *a, [[ingot::gc_ref]] node *b, long c) {
        \\    return c ? a : b;
        \\}
        \\[[ingot::gc_strategy("one")]] long value([[ingot::gc_ref]] node *p) { return p->value; }
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ir = try compileIr(arena.allocator(), source, .{ .emit = .ir });
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc \"one\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "gc \"two\"") != null);
}

test "gc pragmas and annotations produce conservative diagnostics" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "#pragma ingot gc_strategy\n", "expected a strategy name" },
        .{ "#pragma ingot gc_strategy toy poll(toy_poll\n", "expected ) after poll symbol" },
        .{ "#pragma ingot gc_strategy toy load(barrier)\n", "expected when or , in gc_strategy barrier" },
        .{ "#pragma ingot gc_strategy toy bogus(x)\n", "unsupported gc_strategy option bogus" },
        .{ "#pragma ingot gc_strategy toy poll(a) poll(b)\n", "duplicate poll option" },
        .{ "#pragma ingot gc_strategy toy poll(a)\n#pragma ingot gc_strategy toy poll(b)\n", "conflicting redefinition of gc strategy toy" },
        .{ "[[ingot::gc_ref]] long value;\n", "ingot::gc_ref requires a declared GC strategy" },
        .{ "#pragma ingot gc_strategy toy\n[[ingot::gc_ref]] long value;\n", "ingot::gc_ref applies only to pointer objects and parameters" },
        .{ "#pragma ingot gc_strategy toy\n[[ingot::gc(toy)]] long value;\n", "ingot::gc applies only to functions" },
        .{ "[[ingot::gc(missing)]] long f(void);\n", "GC strategy missing is not declared" },
        .{ "#pragma ingot gc_strategy one\n#pragma ingot gc_strategy two\ntypedef struct node node;\n[[ingot::gc_ref]] node *f([[ingot::gc_ref]] node *p) { return p; }\n", "requires ingot::gc(name) when several GC strategies are declared" },
        .{ "#pragma ingot gc_strategy one\n#pragma ingot gc_strategy two\n[[ingot::gc(one)]] long f(void);\n[[ingot::gc(two)]] long f(void);\n", "conflicting GC strategies for a function declared before" },
        .{ "#pragma ingot gc_strategy toy\n[[ingot::gc_ref]] long f(void) { return 0; }\n", "ingot::gc_ref applies only to pointer objects and parameters" },
        .{ "#pragma ingot gc_strategy toy poll(a)\n[[ingot::gc(toy)]] long f(void);\n#pragma ingot gc_strategy toy poll(b)\n", "conflicting redefinition of gc strategy toy" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad_gc.c",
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

test "persistent semantic cache preserves GC annotations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "gc_cache.h",
        .data =
        \\static inline [[ingot::gc("toy")]] [[ingot::gc_ref]] long *cached_id([[ingot::gc_ref]] long *p) {
        \\    return p;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source =
        "#pragma ingot gc_strategy toy poll(toy_poll)\n" ++
        "#include <gc_cache.h>\n" ++
        "[[ingot::gc_ref]] long *entry([[ingot::gc_ref]] long *p) { return cached_id(p); }\n";

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "gc_cache.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const first_ir = try expectObject(first);
        try std.testing.expect(std.mem.indexOf(u8, first_ir, "gc \"toy\"") != null);
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "gc_cache.c",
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
        "gc_cache.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
    try std.testing.expect(std.mem.indexOf(u8, verified_ir, "gc \"toy\"") != null);
    try std.testing.expect(cache.stats().hits > 0);
}
