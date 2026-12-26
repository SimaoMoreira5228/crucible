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

fn cleanTokens(arena: std.mem.Allocator, path: []const u8, source: []const u8, options: crucible.Options) ![]const u8 {
    return expectData(try crucible.query(
        gpa,
        arena,
        std.testing.io,
        path,
        source,
        options,
        .{},
        .tokens,
    ));
}

test "source snapshots expose immutable token and AST views" {
    var store = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer store.deinit();
    const source =
        "#warning \"snap warning\"\n" ++
        "#define N 1\n" ++
        "int f(void) { return N; }\n";
    const change = try store.update("snap.c", source, .{}, .{});
    try std.testing.expect(change.changed);
    const snapshot = change.snapshot;
    try std.testing.expectEqual(@as(u64, 1), snapshot.revision());
    try std.testing.expectEqualStrings("snap.c", snapshot.path());
    try std.testing.expectEqualStrings(source, snapshot.source());
    try std.testing.expectEqual(@as(usize, 1), store.revisionCount());
    try std.testing.expect(store.snapshotAt(1) == snapshot);
    try std.testing.expect(store.snapshotAt(2) == null);

    const tokens = try snapshot.tokens(null);
    try std.testing.expect(tokens.diagnostic == null);
    try std.testing.expect(std.mem.indexOf(u8, tokens.data, "\"kind\":\"tokens\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tokens.data, "\"text\":\"1\"") != null);
    try std.testing.expectEqual(@as(usize, 1), tokens.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, tokens.warnings[0].message, "snap warning") != null);
    try std.testing.expectEqual(snapshot.revision(), tokens.revision);
    try std.testing.expectEqual(snapshot.digest(), tokens.digest);
    try std.testing.expect(tokens == try snapshot.tokens(null));
    var cancel: crucible.Cancel = .{};
    const cancelled = cancel.handle();
    cancel.cancel();
    try std.testing.expectError(error.Cancelled, snapshot.tokens(cancelled));
    try std.testing.expect(tokens == try snapshot.tokens(null));

    const ast_view = try snapshot.ast(null);
    try std.testing.expect(ast_view.diagnostic == null);
    try std.testing.expect(std.mem.indexOf(u8, ast_view.data, "\"tag\":\"function_definition\"") != null);
    try std.testing.expect(ast_view == try snapshot.ast(null));

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(try cleanTokens(arena, "snap.c", source, .{}), tokens.data);
    const clean_ast = try expectData(try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "snap.c",
        source,
        .{},
        .{},
        .ast,
    ));
    try std.testing.expectEqualStrings(clean_ast, ast_view.data);

    const invalid_change = try store.update("invalid.c", "int broken( {\n", .{}, .{});
    try std.testing.expect(invalid_change.changed);
    try std.testing.expectError(error.Cancelled, invalid_change.snapshot.tokens(cancelled));
    const invalid_tokens = try invalid_change.snapshot.tokens(null);
    try std.testing.expect(invalid_tokens.diagnostic == null);
    const invalid_ast = try invalid_change.snapshot.ast(null);
    try std.testing.expect(invalid_ast.failed());
    try std.testing.expect(invalid_ast.diagnostic.?.line == 1);
}

test "snapshot revisions apply edits and invalidate deterministically" {
    var store = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer store.deinit();
    const source = "#define N 1\nint f(void) { return N; }\n";
    const first = try store.update("edit.c", source, .{}, .{});
    try std.testing.expect(first.changed);
    const first_snapshot = first.snapshot;
    const first_tokens = try first_snapshot.tokens(null);
    const position = std.mem.indexOf(u8, source, "1").?;

    const second = try store.apply(&.{.{ .start = position, .end = position + 1, .replacement = "2" }});
    try std.testing.expect(second.changed);
    try std.testing.expect(second.snapshot != first_snapshot);
    try std.testing.expectEqual(@as(u64, 2), second.snapshot.revision());
    try std.testing.expectEqualStrings(source, first_snapshot.source());
    try std.testing.expect(std.mem.indexOf(u8, first_snapshot.source(), "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, second.snapshot.source(), "2") != null);
    try std.testing.expect(first_tokens == try first_snapshot.tokens(null));
    try std.testing.expect(std.mem.indexOf(u8, first_tokens.data, "\"text\":\"1\"") != null);
    const second_tokens = try second.snapshot.tokens(null);
    try std.testing.expect(std.mem.indexOf(u8, second_tokens.data, "\"text\":\"2\"") != null);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        try cleanTokens(arena, "edit.c", second.snapshot.source(), .{}),
        second_tokens.data,
    );

    const same_edit = try store.apply(&.{.{ .start = position, .end = position + 1, .replacement = "2" }});
    try std.testing.expect(!same_edit.changed);
    try std.testing.expect(same_edit.snapshot == second.snapshot);
    try std.testing.expectEqual(@as(u64, 2), same_edit.snapshot.revision());
    const no_edits = try store.apply(&.{});
    try std.testing.expect(!no_edits.changed);
    try std.testing.expect(no_edits.snapshot == second.snapshot);
    const same_update = try store.update("edit.c", second.snapshot.source(), .{}, .{});
    try std.testing.expect(!same_update.changed);
    try std.testing.expect(same_update.snapshot == second.snapshot);

    var twin = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer twin.deinit();
    _ = try twin.update("edit.c", source, .{}, .{});
    const twin_second = try twin.apply(&.{.{ .start = position, .end = position + 1, .replacement = "2" }});
    try std.testing.expectEqual(second.snapshot.revision(), twin_second.snapshot.revision());
    try std.testing.expectEqual(second.snapshot.digest(), twin_second.snapshot.digest());
    try std.testing.expectEqualStrings(
        second_tokens.data,
        (try twin_second.snapshot.tokens(null)).data,
    );

    var macro_store = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer macro_store.deinit();
    const macro_source = "int ext = EXTRA;\n";
    const options_one = crucible.Options{ .predefines = "#define EXTRA 1\n" };
    const options_two = crucible.Options{ .predefines = "#define EXTRA 2\n" };
    const macro_one = try macro_store.update("macro.c", macro_source, options_one, .{});
    const macro_tokens_one = try macro_one.snapshot.tokens(null);
    try std.testing.expect(std.mem.indexOf(u8, macro_tokens_one.data, "\"text\":\"1\"") != null);
    const macro_two = try macro_store.update("macro.c", macro_source, options_two, .{});
    try std.testing.expect(macro_two.changed);
    try std.testing.expect(macro_two.snapshot.revision() == macro_one.snapshot.revision() + 1);
    try std.testing.expect((try macro_one.snapshot.tokens(null)) == macro_tokens_one);
    try std.testing.expect(std.mem.indexOf(u8, macro_tokens_one.data, "\"text\":\"1\"") != null);
    const macro_tokens_two = try macro_two.snapshot.tokens(null);
    try std.testing.expect(std.mem.indexOf(u8, macro_tokens_two.data, "\"text\":\"2\"") != null);
    try std.testing.expectEqualStrings(
        try cleanTokens(arena, "macro.c", macro_source, options_two),
        macro_tokens_two.data,
    );
}

test "snapshot store enforces bounded revisions and edit limits" {
    var empty = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer empty.deinit();
    try std.testing.expect(empty.currentSnapshot() == null);
    try std.testing.expect(empty.snapshotAt(1) == null);
    try std.testing.expectEqual(@as(usize, 0), empty.revisionCount());
    try std.testing.expectError(error.NoRevision, empty.apply(&.{}));

    var store = crucible.SnapshotStore.initWithLimits(gpa, std.testing.io, .{
        .max_revisions = 2,
        .max_source_bytes = 32,
    });
    defer store.deinit();
    const initial = try store.update("limit.c", "int a;\n", .{}, .{});
    try std.testing.expect(initial.changed);
    const unchanged = try store.update("limit.c", "int a;\n", .{}, .{});
    try std.testing.expect(!unchanged.changed);
    try std.testing.expect(unchanged.snapshot == initial.snapshot);
    try std.testing.expectEqual(@as(usize, 1), store.revisionCount());

    try std.testing.expectError(
        error.InvalidEdit,
        store.apply(&.{.{ .start = 0, .end = 99, .replacement = "x" }}),
    );
    try std.testing.expect(store.currentSnapshot().?.revision() == 1);
    const changed = try store.apply(&.{.{ .start = 4, .end = 5, .replacement = "b" }});
    try std.testing.expect(changed.changed);
    try std.testing.expectEqual(@as(u64, 2), changed.snapshot.revision());
    try std.testing.expectEqualStrings("int b;\n", changed.snapshot.source());
    try std.testing.expectError(
        error.InvalidEdit,
        store.apply(&.{
            .{ .start = 5, .end = 6, .replacement = "c" },
            .{ .start = 4, .end = 5, .replacement = "d" },
        }),
    );
    try std.testing.expectEqualStrings("int b;\n", store.currentSnapshot().?.source());
    try std.testing.expectError(
        error.SourceTooLarge,
        store.update("limit.c", "int this_source_is_longer_than_thirty_two_bytes;\n", .{}, .{}),
    );
    try std.testing.expectEqual(@as(u64, 2), store.currentSnapshot().?.revision());
    const third = try store.update("limit.c", "int c;\n", .{}, .{});
    try std.testing.expect(third.changed);
    try std.testing.expectEqual(@as(u64, 3), third.snapshot.revision());
    try std.testing.expectEqual(@as(usize, 2), store.revisionCount());
    try std.testing.expect(store.snapshotAt(1) == null);
    try std.testing.expect(store.snapshotAt(2) == changed.snapshot);
    try std.testing.expect(store.snapshotAt(3) == third.snapshot);
    try std.testing.expect(store.snapshotAt(4) == null);
}

test "snapshot views invalidate when headers and probes change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 1;\n" });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source =
        "#warning \"snap include\"\n" ++
        "#include <dep.h>\n" ++
        "#if __has_include(<later.h>)\n" ++
        "#include <later.h>\n" ++
        "int use = header_value + later;\n" ++
        "#else\n" ++
        "int use = header_value;\n" ++
        "#endif\n";
    var store = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer store.deinit();
    const change = try store.update("deps.c", source, options, .{});
    const snapshot = change.snapshot;
    const first = try snapshot.tokens(null);
    try std.testing.expect(first.diagnostic == null);
    try std.testing.expectEqual(@as(usize, 1), first.warnings.len);
    try std.testing.expectEqual(@as(usize, 1), first.includes.len);
    try std.testing.expectEqual(@as(usize, 2), first.probes.len);
    try std.testing.expect(std.mem.indexOf(u8, first.data, "\"text\":\"header_value\"") != null);
    try std.testing.expect(first == try snapshot.tokens(null));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.h", .data = "int header_value = 2;\n" });
    const second = try snapshot.tokens(null);
    try std.testing.expect(second != first);
    try std.testing.expect(std.mem.indexOf(u8, first.data, "\"text\":\"1\"") != null or
        std.mem.indexOf(u8, first.data, "\"text\":\"header_value\"") != null);
    try std.testing.expect(second.diagnostic == null);
    try std.testing.expectEqual(@as(usize, 1), second.warnings.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(try cleanTokens(arena, "deps.c", source, options), second.data);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "later.h", .data = "int later = 1;\n" });
    const third = try snapshot.tokens(null);
    try std.testing.expect(third != second);
    try std.testing.expect(std.mem.indexOf(u8, third.data, "\"text\":\"1\"") != null);
    try std.testing.expectEqualStrings(try cleanTokens(arena, "deps.c", source, options), third.data);
    try std.testing.expectEqualStrings(
        try cleanTokens(arena, "deps.c", source, options),
        (try snapshot.tokens(null)).data,
    );
    try std.testing.expect(third == try snapshot.tokens(null));

    try tmp.dir.deleteFile(std.testing.io, "later.h");
    const fourth = try snapshot.tokens(null);
    try std.testing.expect(fourth != third);
    try std.testing.expect(std.mem.indexOf(u8, third.data, "\"text\":\"later\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fourth.data, "\"text\":\"use\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fourth.data, "\"text\":\"later\"") == null);
    try std.testing.expectEqualStrings(try cleanTokens(arena, "deps.c", source, options), fourth.data);
}

test "snapshot failed views revalidate and include lists stay deterministic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.h", .data = "int b = 2;\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.h", .data = "int a = 1;\n" });
    var store = crucible.SnapshotStore.init(gpa, std.testing.io);
    defer store.deinit();
    const ordered_source = "#include <b.h>\n#include <a.h>\nint sum = a + b;\n";
    const ordered = try store.update("ordered.c", ordered_source, options, .{});
    const ordered_view = try ordered.snapshot.tokens(null);
    try std.testing.expect(ordered_view.diagnostic == null);
    try std.testing.expectEqual(@as(usize, 2), ordered_view.includes.len);
    try std.testing.expect(std.mem.endsWith(u8, ordered_view.includes[0], "/a.h"));
    try std.testing.expect(std.mem.endsWith(u8, ordered_view.includes[1], "/b.h"));
    try std.testing.expectEqual(@as(usize, 2), ordered_view.dependencies.len);
    try std.testing.expect(std.mem.endsWith(u8, ordered_view.dependencies[0].path, "/a.h"));
    try std.testing.expect(std.mem.endsWith(u8, ordered_view.dependencies[1].path, "/b.h"));

    const gone_source = "#include <gone.h>\nint use = gone_value;\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gone.h", .data = "int gone_value = 4;\n" });
    const present = try store.update("gone.c", gone_source, options, .{});
    const before = try present.snapshot.tokens(null);
    try std.testing.expect(before.diagnostic == null);
    try std.testing.expectEqual(@as(usize, 1), before.includes.len);

    try tmp.dir.deleteFile(std.testing.io, "gone.h");
    const missing = try present.snapshot.tokens(null);
    try std.testing.expect(missing != before);
    try std.testing.expect(missing.failed());
    try std.testing.expectEqual(@as(usize, 1), missing.probes.len);
    try std.testing.expect(!missing.probes[0].found);
    try std.testing.expect(missing == try present.snapshot.tokens(null));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gone.h", .data = "int gone_value = 9;\n" });
    const restored = try present.snapshot.tokens(null);
    try std.testing.expect(restored != missing);
    try std.testing.expect(restored.diagnostic == null);
    try std.testing.expectEqual(@as(usize, 1), restored.includes.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        try cleanTokens(arena_state.allocator(), "gone.c", gone_source, options),
        restored.data,
    );
    try std.testing.expect(restored == try present.snapshot.tokens(null));
}

test "retained snapshots survive eviction and apply from older revisions" {
    var retained: *crucible.Snapshot = undefined;
    {
        var store = crucible.SnapshotStore.initWithLimits(gpa, std.testing.io, .{ .max_revisions = 1 });
        defer store.deinit();
        const base = try store.update("rev.c", "int x = 1;\n", .{}, .{});
        retained = base.snapshot.retain();

        const second = try store.apply(&.{.{ .start = 8, .end = 9, .replacement = "2" }});
        try std.testing.expectEqual(@as(u64, 2), second.snapshot.revision());
        try std.testing.expect(store.snapshotAt(1) == null);
        try std.testing.expectEqual(@as(usize, 1), store.revisionCount());
        const second_tokens = try second.snapshot.tokens(null);
        try std.testing.expect(std.mem.indexOf(u8, second_tokens.data, "\"text\":\"2\"") != null);

        const third = try store.applyFrom(retained, &.{.{ .start = 8, .end = 9, .replacement = "3" }});
        try std.testing.expect(third.changed);
        try std.testing.expectEqual(@as(u64, 3), third.snapshot.revision());
        try std.testing.expectEqualStrings("int x = 3;\n", third.snapshot.source());
        const third_view = try third.snapshot.tokens(null);
        try std.testing.expect(std.mem.indexOf(u8, third_view.data, "\"text\":\"3\"") != null);
        try std.testing.expect(third_view == try third.snapshot.tokens(null));
        try std.testing.expectEqual(@as(usize, 1), store.revisionCount());
        try std.testing.expect(store.snapshotAt(2) == null);
        try std.testing.expect(store.snapshotAt(3) == third.snapshot);
    }
    defer retained.release();
    try std.testing.expectEqualStrings("int x = 1;\n", retained.source());
    const view = try retained.tokens(null);
    try std.testing.expect(view.diagnostic == null);
    try std.testing.expect(std.mem.indexOf(u8, view.data, "\"text\":\"1\"") != null);
}
