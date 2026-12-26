const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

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

test "cancellation stops compile and query work with bounded cleanup" {
    var cancel: crucible.Cancel = .{};
    const cancelled = cancel.handle();
    cancel.cancel();

    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const result = crucible.compile(
            gpa,
            arena_state.allocator(),
            std.testing.io,
            "cancel.c",
            "int main(void) { return 0; }\n",
            .{},
            .{ .emit = .ir, .cancel = cancelled },
        );
        try std.testing.expectError(error.Cancelled, result);
    }
    try std.testing.expect(cancel.checkCount() > 0);

    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const queried = crucible.query(
            gpa,
            arena_state.allocator(),
            std.testing.io,
            "cancel.c",
            "int main(void) { return 0; }\n",
            .{},
            .{ .cancel = cancelled },
            .tokens,
        );
        try std.testing.expectError(error.Cancelled, queried);
    }

    {
        var cache = crucible.QueryCache.init(gpa, std.testing.io, .{});
        defer cache.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const queried = cache.query(
            arena_state.allocator(),
            "cancel.c",
            "int main(void) { return 0; }\n",
            .{},
            .{ .cancel = cancelled },
            .tokens,
        );
        try std.testing.expectError(error.Cancelled, queried);
        try std.testing.expectEqual(crucible.QueryCacheStats{
            .hits = 0,
            .misses = 0,
            .invalidations = 0,
            .evictions = 0,
            .entries = 0,
            .bytes = 0,
        }, cache.stats());
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const fresh = cancel.handle();
    const compiled = try crucible.compile(
        gpa,
        arena_state.allocator(),
        std.testing.io,
        "cancel.c",
        "int main(void) { return 0; }\n",
        .{},
        .{ .emit = .ir, .cancel = fresh },
    );
    _ = try expectObject(compiled);

    const Waiter = struct {
        cancel: *crucible.Cancel,
        ready: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            self.ready.store(true, .release);
            while (self.cancel.checkCount() == 0) std.Thread.yield() catch {};
            self.cancel.cancel();
        }
    };
    var waiter_cancel: crucible.Cancel = .{};
    const waiter_token = waiter_cancel.handle();
    var ready = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{Waiter{
        .cancel = &waiter_cancel,
        .ready = &ready,
    }});
    defer thread.join();
    while (!ready.load(.acquire)) std.Thread.yield() catch {};

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..30_000) |_| {
        try source.appendSlice(gpa, "long value;\n");
    }
    var mid_state: std.heap.ArenaAllocator = .init(gpa);
    defer mid_state.deinit();
    const interrupted = crucible.compile(
        gpa,
        mid_state.allocator(),
        std.testing.io,
        "large.c",
        source.items,
        .{},
        .{ .emit = .ir, .cancel = waiter_token },
    );
    try std.testing.expectError(error.Cancelled, interrupted);
}

test "query cache reuses and invalidates on source and options changes" {
    var cache = crucible.QueryCache.init(gpa, std.testing.io, .{});
    defer cache.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source_one = "#define N 1\nint value = N;\n";
    const first = try expectData(try cache.query(arena, "query.c", source_one, .{}, .{}, .tokens));
    try std.testing.expectEqual(crucible.QueryCacheStats{
        .hits = 0,
        .misses = 1,
        .invalidations = 0,
        .evictions = 0,
        .entries = 1,
        .bytes = cache.stats().bytes,
    }, cache.stats());
    try std.testing.expectEqualStrings(first, try expectData(try cache.query(
        arena,
        "query.c",
        source_one,
        .{},
        .{},
        .tokens,
    )));
    try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);

    const source_two = "#define N 2\nint value = N;\n";
    const changed = try expectData(try cache.query(arena, "query.c", source_two, .{}, .{}, .tokens));
    try std.testing.expect(!std.mem.eql(u8, first, changed));
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"text\":\"2\"") != null);
    const clean_source = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "query.c",
        source_two,
        .{},
        .{},
        .tokens,
    );
    try std.testing.expectEqualStrings(try expectData(clean_source), changed);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().invalidations);

    const predefined = "int value = N;\n";
    const options_one = crucible.Options{ .predefines = "#define N 10\n" };
    const options_two = crucible.Options{ .predefines = "#define N 20\n" };
    const option_result_one = try expectData(try cache.query(
        arena,
        "options.c",
        predefined,
        options_one,
        .{},
        .tokens,
    ));
    try std.testing.expect(std.mem.indexOf(u8, option_result_one, "\"text\":\"10\"") != null);
    const option_result_two = try expectData(try cache.query(
        arena,
        "options.c",
        predefined,
        options_two,
        .{},
        .tokens,
    ));
    try std.testing.expect(std.mem.indexOf(u8, option_result_two, "\"text\":\"20\"") != null);
    const clean_options = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "options.c",
        predefined,
        options_two,
        .{},
        .tokens,
    );
    try std.testing.expectEqualStrings(try expectData(clean_options), option_result_two);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().invalidations);
    try std.testing.expectEqual(@as(usize, 4), cache.stats().misses);
}

test "query cache invalidates on dependency changes and preserves outputs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 1;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source =
        "#warning \"cached query\"\n" ++
        "#include <dep.h>\n" ++
        "#if __has_include(<later.h>)\nint later = 1;\n#else\nint later = 0;\n#endif\n";
    var cache = crucible.QueryCache.init(gpa, std.testing.io, .{});
    defer cache.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var warnings: std.ArrayList(crucible.Warning) = .empty;
    var includes: std.ArrayList([]const u8) = .empty;
    var probes: std.ArrayList(crucible.IncludeProbe) = .empty;
    const settings = crucible.Settings{
        .warnings = &warnings,
        .includes = &includes,
        .probes = &probes,
    };
    const first = try expectData(try cache.query(arena, "deps.c", source, options, settings, .tokens));
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    try std.testing.expectEqual(@as(usize, 1), includes.items.len);
    try std.testing.expectEqual(@as(usize, 2), probes.items.len);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"text\":\"header_value\"") != null);

    warnings.clearRetainingCapacity();
    includes.clearRetainingCapacity();
    probes.clearRetainingCapacity();
    const renewed = try expectData(try cache.query(arena, "deps.c", source, options, settings, .tokens));
    try std.testing.expectEqualStrings(first, renewed);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    try std.testing.expect(std.mem.indexOf(u8, warnings.items[0].message, "cached query") != null);
    try std.testing.expectEqual(@as(usize, 1), includes.items.len);
    try std.testing.expectEqual(@as(usize, 2), probes.items.len);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 2;\n" });
    warnings.clearRetainingCapacity();
    includes.clearRetainingCapacity();
    probes.clearRetainingCapacity();
    const changed = try expectData(try cache.query(arena, "deps.c", source, options, settings, .tokens));
    try std.testing.expect(!std.mem.eql(u8, first, changed));
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"text\":\"header_value\"") != null);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().invalidations);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().misses);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "later.h", .data = "int probe = 1;\n" });
    warnings.clearRetainingCapacity();
    includes.clearRetainingCapacity();
    probes.clearRetainingCapacity();
    const probed = try expectData(try cache.query(arena, "deps.c", source, options, settings, .tokens));
    try std.testing.expect(!std.mem.eql(u8, changed, probed));
    try std.testing.expect(std.mem.indexOf(u8, probed, "\"text\":\"later\"") != null);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().invalidations);
    try std.testing.expectEqual(@as(usize, 3), cache.stats().misses);

    var clean_warnings: std.ArrayList(crucible.Warning) = .empty;
    var clean_includes: std.ArrayList([]const u8) = .empty;
    var clean_probes: std.ArrayList(crucible.IncludeProbe) = .empty;
    const clean = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "deps.c",
        source,
        options,
        .{
            .warnings = &clean_warnings,
            .includes = &clean_includes,
            .probes = &clean_probes,
        },
        .tokens,
    );
    try std.testing.expectEqualStrings(try expectData(clean), probed);
    try std.testing.expectEqual(clean_warnings.items.len, warnings.items.len);
    try std.testing.expectEqual(clean_includes.items.len, includes.items.len);
    try std.testing.expectEqual(clean_probes.items.len, probes.items.len);
}

test "query cache enforces bounded entries and bytes" {
    var cache = crucible.QueryCache.init(gpa, std.testing.io, .{
        .max_entries = 1,
        .max_bytes = 4096,
    });
    defer cache.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try expectData(try cache.query(arena, "a.c", "int a;\n", .{}, .{}, .tokens));
    const second = try expectData(try cache.query(arena, "b.c", "int b;\n", .{}, .{}, .tokens));
    try std.testing.expect(!std.mem.eql(u8, first, second));
    var stats = cache.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.entries);
    try std.testing.expectEqual(@as(usize, 1), stats.evictions);
    try std.testing.expect(stats.bytes <= 4096);
    _ = try expectData(try cache.query(arena, "b.c", "int b;\n", .{}, .{}, .tokens));
    stats = cache.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.hits);
    try std.testing.expectEqual(@as(usize, 2), stats.misses);

    var tiny = crucible.QueryCache.init(gpa, std.testing.io, .{
        .max_entries = 4,
        .max_bytes = 64,
    });
    defer tiny.deinit();
    _ = try expectData(try tiny.query(arena, "large.c", "int value;\n", .{}, .{}, .tokens));
    const tiny_stats = tiny.stats();
    try std.testing.expectEqual(@as(usize, 0), tiny_stats.entries);
    try std.testing.expect(tiny_stats.bytes <= 64);
}

test "query cache invalidates failed preprocessor queries on header changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = "#include <missing.h>\nint value = missing_value;\n";
    var cache = crucible.QueryCache.init(gpa, std.testing.io, .{});
    defer cache.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try cache.query(arena, "missing.c", source, options, .{}, .tokens);
    try std.testing.expect(first == .failed);
    try std.testing.expect(std.mem.indexOf(u8, first.failed.message, "header not found") != null);
    const second = try cache.query(arena, "missing.c", source, options, .{}, .tokens);
    try std.testing.expect(second == .failed);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().hits);
    try std.testing.expectEqual(@as(usize, 1), cache.stats().misses);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "missing.h", .data = "int missing_value = 5;\n" });
    const found = try expectData(try cache.query(arena, "missing.c", source, options, .{}, .tokens));
    try std.testing.expect(std.mem.indexOf(u8, found, "\"text\":\"missing_value\"") != null);
    try std.testing.expectEqualStrings(
        try expectData(try crucible.query(gpa, arena, std.testing.io, "missing.c", source, options, .{}, .tokens)),
        found,
    );
    try std.testing.expectEqual(@as(usize, 1), cache.stats().invalidations);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().misses);

    try tmp.dir.deleteFile(std.testing.io, "missing.h");
    const gone = try cache.query(arena, "missing.c", source, options, .{}, .tokens);
    try std.testing.expect(gone == .failed);
    try std.testing.expect(std.mem.indexOf(u8, gone.failed.message, "header not found") != null);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().invalidations);
    try std.testing.expectEqual(@as(usize, 3), cache.stats().misses);
}
