const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const DiskInfo = struct {
    entries: usize,
    bytes: usize,
};

fn expectData(result: crucible.QueryResult) ![]const u8 {
    return switch (result) {
        .data => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("query failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
}

fn expectFailure(result: crucible.QueryResult) !crucible.Diagnostic {
    return switch (result) {
        .failed => |diagnostic| diagnostic,
        .data => return error.TestUnexpectedResult,
    };
}

fn clearLists(
    warnings: *std.ArrayList(crucible.Warning),
    includes: *std.ArrayList([]const u8),
    probes: *std.ArrayList(crucible.IncludeProbe),
) void {
    warnings.clearRetainingCapacity();
    includes.clearRetainingCapacity();
    probes.clearRetainingCapacity();
}

fn cleanTokens(
    arena: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    options: crucible.Options,
    warnings: *std.ArrayList(crucible.Warning),
    includes: *std.ArrayList([]const u8),
    probes: *std.ArrayList(crucible.IncludeProbe),
) ![]const u8 {
    return expectData(try crucible.query(
        gpa,
        arena,
        std.testing.io,
        path,
        source,
        options,
        .{
            .warnings = warnings,
            .includes = includes,
            .probes = probes,
        },
        .tokens,
    ));
}

fn queryDiskInfo(io: std.Io, directory: []const u8) !DiskInfo {
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var entries: usize = 0;
    var bytes: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".igqc")) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        entries += 1;
        bytes += @intCast(stat.size);
    }
    return .{ .entries = entries, .bytes = bytes };
}

fn corruptEntries(io: std.Io, arena: std.mem.Allocator, directory: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var corrupted: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".igqc")) continue;
        const path = try std.fs.path.join(arena, &.{ directory, entry.name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "corrupt entry" });
        corrupted += 1;
    }
    return corrupted;
}

test "persistent query cache reuses entries across restarts and invalidates edits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 1;\n" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directory = try std.fs.path.join(arena, &.{ root, "queries" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source =
        "#warning \"persistent warning\"\n" ++
        "#include <dep.h>\n" ++
        "#if __has_include(<later.h>)\n" ++
        "#include <later.h>\n" ++
        "int extra = later;\n" ++
        "#else\n" ++
        "int extra = 0;\n" ++
        "#endif\n" ++
        "int use = header_value + extra;\n";

    var warnings: std.ArrayList(crucible.Warning) = .empty;
    var includes: std.ArrayList([]const u8) = .empty;
    var probes: std.ArrayList(crucible.IncludeProbe) = .empty;
    var clean_warnings: std.ArrayList(crucible.Warning) = .empty;
    var clean_includes: std.ArrayList([]const u8) = .empty;
    var clean_probes: std.ArrayList(crucible.IncludeProbe) = .empty;
    const settings = crucible.Settings{
        .warnings = &warnings,
        .includes = &includes,
        .probes = &probes,
    };

    var first: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        first = try expectData(try cache.query(arena, "persist.c", source, options, settings, .tokens));
        try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
        try std.testing.expectEqual(@as(usize, 1), includes.items.len);
        try std.testing.expectEqual(@as(usize, 2), probes.items.len);
        const clean = try cleanTokens(
            arena,
            "persist.c",
            source,
            options,
            &clean_warnings,
            &clean_includes,
            &clean_probes,
        );
        try std.testing.expectEqualStrings(clean, first);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
        const disk = try queryDiskInfo(std.testing.io, directory);
        try std.testing.expectEqual(@as(usize, 1), disk.entries);
        try std.testing.expect(disk.bytes > 0);
    }

    clearLists(&warnings, &includes, &probes);
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "persist.c", source, options, settings, .tokens));
        try std.testing.expectEqualStrings(first, reused);
        try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
        try std.testing.expectEqualStrings(clean_warnings.items[0].message, warnings.items[0].message);
        try std.testing.expectEqual(@as(usize, 1), includes.items.len);
        try std.testing.expectEqualStrings(clean_includes.items[0], includes.items[0]);
        try std.testing.expectEqual(@as(usize, 2), probes.items.len);
        try std.testing.expectEqual(clean_probes.items[0].found, probes.items[0].found);
        try std.testing.expectEqual(clean_probes.items[1].found, probes.items[1].found);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 1), stats.hits);
        try std.testing.expectEqual(@as(usize, 0), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 2;\n" });
    clearLists(&warnings, &includes, &probes);
    clearLists(&clean_warnings, &clean_includes, &clean_probes);
    var changed: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        changed = try expectData(try cache.query(arena, "persist.c", source, options, settings, .tokens));
        try std.testing.expect(!std.mem.eql(u8, first, changed));
        const clean = try cleanTokens(
            arena,
            "persist.c",
            source,
            options,
            &clean_warnings,
            &clean_includes,
            &clean_probes,
        );
        try std.testing.expectEqualStrings(clean, changed);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.invalidations);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
        try std.testing.expectEqual(@as(usize, 1), (try queryDiskInfo(std.testing.io, directory)).entries);
    }
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "persist.c", source, options, .{}, .tokens));
        try std.testing.expectEqualStrings(changed, reused);
        try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
        try std.testing.expectEqual(@as(usize, 0), cache.stats().misses);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "later.h", .data = "int later = 3;\n" });
    clearLists(&warnings, &includes, &probes);
    clearLists(&clean_warnings, &clean_includes, &clean_probes);
    var probed: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        probed = try expectData(try cache.query(arena, "persist.c", source, options, settings, .tokens));
        try std.testing.expect(!std.mem.eql(u8, changed, probed));
        try std.testing.expect(std.mem.indexOf(u8, probed, "\"text\":\"later\"") != null);
        const clean = try cleanTokens(
            arena,
            "persist.c",
            source,
            options,
            &clean_warnings,
            &clean_includes,
            &clean_probes,
        );
        try std.testing.expectEqualStrings(clean, probed);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.invalidations);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
    }
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "persist.c", source, options, .{}, .tokens));
        try std.testing.expectEqualStrings(probed, reused);
        try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
        try std.testing.expectEqual(@as(usize, 0), cache.stats().misses);
    }

    try tmp.dir.deleteFile(std.testing.io, "later.h");
    clearLists(&warnings, &includes, &probes);
    clearLists(&clean_warnings, &clean_includes, &clean_probes);
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const fallback = try expectData(try cache.query(arena, "persist.c", source, options, settings, .tokens));
        try std.testing.expect(!std.mem.eql(u8, probed, fallback));
        try std.testing.expect(std.mem.indexOf(u8, fallback, "\"text\":\"later\"") == null);
        const clean = try cleanTokens(
            arena,
            "persist.c",
            source,
            options,
            &clean_warnings,
            &clean_includes,
            &clean_probes,
        );
        try std.testing.expectEqualStrings(clean, fallback);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.invalidations);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
    }
}

test "persistent query cache stores failed diagnostics and revalidates headers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directory = try std.fs.path.join(arena, &.{ root, "failed-queries" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#warning \"missing warning\"\n#include <missing.h>\nint value = missing_value;\n";

    var first_message: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        var arena_local = std.heap.ArenaAllocator.init(gpa);
        defer arena_local.deinit();
        const failure = try expectFailure(try cache.query(
            arena_local.allocator(),
            "missing.c",
            source,
            options,
            .{},
            .tokens,
        ));
        try std.testing.expect(std.mem.indexOf(u8, failure.message, "header not found") != null);
        first_message = try arena.dupe(u8, failure.message);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
        try std.testing.expectEqual(@as(usize, 1), (try queryDiskInfo(std.testing.io, directory)).entries);
    }

    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        var arena_local = std.heap.ArenaAllocator.init(gpa);
        defer arena_local.deinit();
        const failure = try expectFailure(try cache.query(
            arena_local.allocator(),
            "missing.c",
            source,
            options,
            .{},
            .tokens,
        ));
        try std.testing.expectEqualStrings(first_message, failure.message);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 1), stats.hits);
        try std.testing.expectEqual(@as(usize, 0), stats.misses);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "missing.h", .data = "int missing_value = 7;\n" });
    var found: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        found = try expectData(try cache.query(arena, "missing.c", source, options, .{}, .tokens));
        try std.testing.expect(std.mem.indexOf(u8, found, "\"text\":\"missing_value\"") != null);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.invalidations);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
    }

    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "missing.c", source, options, .{}, .tokens));
        try std.testing.expectEqualStrings(found, reused);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 1), stats.hits);
        try std.testing.expectEqual(@as(usize, 0), stats.misses);
    }

    try tmp.dir.deleteFile(std.testing.io, "missing.h");
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        var arena_local = std.heap.ArenaAllocator.init(gpa);
        defer arena_local.deinit();
        const failure = try expectFailure(try cache.query(
            arena_local.allocator(),
            "missing.c",
            source,
            options,
            .{},
            .tokens,
        ));
        try std.testing.expectEqualStrings(first_message, failure.message);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.invalidations);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
    }
}

test "persistent query cache recovers corruption and enforces disk capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const bounded = try std.fs.path.join(arena, &.{ root, "bounded" });

    var first: []const u8 = undefined;
    var second: []const u8 = undefined;
    var third: []const u8 = undefined;
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{ .max_entries = 1, .max_bytes = 4096 },
            bounded,
            .{ .max_entries = 2, .max_bytes = 4096 },
        );
        defer cache.deinit();
        first = try expectData(try cache.query(arena, "a.c", "int a;\n", .{}, .{}, .tokens));
        second = try expectData(try cache.query(arena, "b.c", "int b;\n", .{}, .{}, .tokens));
        third = try expectData(try cache.query(arena, "c.c", "int c;\n", .{}, .{}, .tokens));
        try std.testing.expect(!std.mem.eql(u8, first, second));
        try std.testing.expect(!std.mem.eql(u8, second, third));
        const disk = try queryDiskInfo(std.testing.io, bounded);
        try std.testing.expect(disk.entries <= 2);
        try std.testing.expect(disk.bytes <= 4096);
        try std.testing.expectEqual(@as(usize, 1), cache.stats().entries);
    }

    const corrupted = try corruptEntries(std.testing.io, arena, bounded);
    try std.testing.expectEqual(@as(usize, 2), corrupted);
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{ .max_entries = 1, .max_bytes = 4096 },
            bounded,
            .{ .max_entries = 2, .max_bytes = 4096 },
        );
        defer cache.deinit();
        const recovered = try expectData(try cache.query(arena, "c.c", "int c;\n", .{}, .{}, .tokens));
        try std.testing.expectEqualStrings(third, recovered);
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        const disk = try queryDiskInfo(std.testing.io, bounded);
        try std.testing.expect(disk.entries <= 2);
        try std.testing.expect(disk.bytes <= 4096);
    }
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            bounded,
            .{ .max_entries = 2, .max_bytes = 4096 },
        );
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "c.c", "int c;\n", .{}, .{}, .tokens));
        try std.testing.expectEqualStrings(third, reused);
        try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
        try std.testing.expectEqual(@as(usize, 0), cache.stats().misses);
    }

    const wide = try std.fs.path.join(arena, &.{ root, "wide" });
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            wide,
            .{ .max_entries = 8, .max_bytes = 1024 * 1024 },
        );
        defer cache.deinit();
        _ = try expectData(try cache.query(arena, "w1.c", "int w1;\n", .{}, .{}, .tokens));
        _ = try expectData(try cache.query(arena, "w2.c", "int w2;\n", .{}, .{}, .tokens));
        _ = try expectData(try cache.query(arena, "w3.c", "int w3;\n", .{}, .{}, .tokens));
        try std.testing.expectEqual(@as(usize, 3), (try queryDiskInfo(std.testing.io, wide)).entries);
    }
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            wide,
            .{ .max_entries = 1, .max_bytes = 1024 * 1024 },
        );
        defer cache.deinit();
        const disk = try queryDiskInfo(std.testing.io, wide);
        try std.testing.expectEqual(@as(usize, 1), disk.entries);
        try std.testing.expect(disk.bytes <= 1024 * 1024);
    }

    const probe_dir = try std.fs.path.join(arena, &.{ root, "probe-size" });
    var entry_size: usize = 0;
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            probe_dir,
            .{},
        );
        defer cache.deinit();
        _ = try expectData(try cache.query(arena, "a_one.c", "int value_a;\n", .{}, .{}, .tokens));
        entry_size = (try queryDiskInfo(std.testing.io, probe_dir)).bytes;
    }
    const byte_dir = try std.fs.path.join(arena, &.{ root, "byte-limit" });
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            byte_dir,
            .{ .max_entries = 4, .max_bytes = entry_size },
        );
        defer cache.deinit();
        _ = try expectData(try cache.query(arena, "a_one.c", "int value_a;\n", .{}, .{}, .tokens));
        _ = try expectData(try cache.query(arena, "b_two.c", "int value_b;\n", .{}, .{}, .tokens));
        const disk = try queryDiskInfo(std.testing.io, byte_dir);
        try std.testing.expectEqual(@as(usize, 1), disk.entries);
        try std.testing.expect(disk.bytes <= entry_size);
    }

    const tiny = try std.fs.path.join(arena, &.{ root, "tiny" });
    {
        var cache = try crucible.QueryCache.initPersistent(
            gpa,
            std.testing.io,
            .{},
            tiny,
            .{ .max_entries = 4, .max_bytes = 32 },
        );
        defer cache.deinit();
        const result = try expectData(try cache.query(arena, "tiny.c", "int tiny;\n", .{}, .{}, .tokens));
        try std.testing.expect(std.mem.indexOf(u8, result, "\"kind\":\"tokens\"") != null);
        try std.testing.expectEqual(@as(usize, 0), (try queryDiskInfo(std.testing.io, tiny)).entries);
    }
}

test "persistent query cache leaves disk state untouched on cancellation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directory = try std.fs.path.join(arena, &.{ root, "cancel-queries" });

    var first: []const u8 = undefined;
    var disk_bytes: usize = 0;
    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        first = try expectData(try cache.query(arena, "first.c", "int first;\n", .{}, .{}, .tokens));
        const disk = try queryDiskInfo(std.testing.io, directory);
        try std.testing.expectEqual(@as(usize, 1), disk.entries);
        disk_bytes = disk.bytes;

        var cancel: crucible.Cancel = .{};
        const cancelled = cancel.handle();
        cancel.cancel();
        try std.testing.expectError(error.Cancelled, cache.query(
            arena,
            "second.c",
            "int second;\n",
            .{},
            .{ .cancel = cancelled },
            .tokens,
        ));
        const stats = cache.stats();
        try std.testing.expectEqual(@as(usize, 0), stats.hits);
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.entries);
        const after = try queryDiskInfo(std.testing.io, directory);
        try std.testing.expectEqual(@as(usize, 1), after.entries);
        try std.testing.expectEqual(disk_bytes, after.bytes);
    }

    {
        var cache = try crucible.QueryCache.initPersistent(gpa, std.testing.io, .{}, directory, .{});
        defer cache.deinit();
        const reused = try expectData(try cache.query(arena, "first.c", "int first;\n", .{}, .{}, .tokens));
        try std.testing.expectEqualStrings(first, reused);
        try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
    }
}
