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
