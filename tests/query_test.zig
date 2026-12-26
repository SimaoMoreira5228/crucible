const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn collectTags(arena: std.mem.Allocator, value: std.json.Value, tags: *std.ArrayList([]const u8)) !void {
    if (value != .object) return;
    const object = value.object;
    if (object.get("tag")) |tag_value| {
        if (tag_value == .string) try tags.append(arena, tag_value.string);
    }
    if (object.get("children")) |children| {
        if (children == .array) {
            for (children.array.items) |child| try collectTags(arena, child, tags);
        }
    }
}

test "token queries expose expanded tokens with provenance" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const result = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "query.c",
        "#define N 3\nint value = N + 1;\n",
        .{},
        .{ .warnings = &warnings },
        .tokens,
    );
    const data = switch (result) {
        .data => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, data, .{});
    try std.testing.expectEqualStrings("tokens", parsed.value.object.get("kind").?.string);
    const tokens = parsed.value.object.get("tokens").?.array.items;
    try std.testing.expect(tokens.len > 0);

    var found_three = false;
    var found_int = false;
    for (tokens) |token| {
        if (token != .object) return error.TestUnexpectedResult;
        const text = token.object.get("text").?.string;
        const file = token.object.get("file").?.string;
        const line = token.object.get("line").?.integer;
        try std.testing.expect(std.mem.endsWith(u8, file, "query.c"));
        try std.testing.expect(line >= 1);
        if (std.mem.eql(u8, text, "3")) found_three = true;
        if (std.mem.eql(u8, text, "int")) found_int = true;
        try std.testing.expect(!std.mem.eql(u8, text, "N"));
    }
    try std.testing.expect(found_three);
    try std.testing.expect(found_int);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
}

test "AST queries expose parsed structure and diagnostics" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const source =
        \\#warning "query warning"
        \\typedef int word;
        \\int add(int a, int b) { return a + b; }
        \\
    ;
    const result = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "ast_query.c",
        source,
        .{},
        .{ .warnings = &warnings },
        .ast,
    );
    const data = switch (result) {
        .data => |bytes| bytes,
        .failed => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, data, .{});
    try std.testing.expectEqualStrings("ast", parsed.value.object.get("kind").?.string);
    var tags: std.ArrayList([]const u8) = .empty;
    try collectTags(arena, parsed.value.object.get("ast").?, &tags);
    try std.testing.expect(tags.items.len > 0);
    try std.testing.expectEqualStrings("translation_unit", tags.items[0]);
    var found_definition = false;
    var found_declaration = false;
    var found_binary = false;
    for (tags.items) |tag| {
        if (std.mem.eql(u8, tag, "function_definition")) found_definition = true;
        if (std.mem.eql(u8, tag, "declaration")) found_declaration = true;
        if (std.mem.eql(u8, tag, "binary")) found_binary = true;
    }
    try std.testing.expect(found_definition);
    try std.testing.expect(found_declaration);
    try std.testing.expect(found_binary);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);

    const failed = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "bad_query.c",
        "int broken( {\n",
        .{},
        .{},
        .ast,
    );
    switch (failed) {
        .data => return error.TestUnexpectedResult,
        .failed => |diagnostic| {
            try std.testing.expectEqual(@as(u32, 1), diagnostic.line);
            try std.testing.expect(diagnostic.message.len > 0);
        },
    }

    const token_only = try crucible.query(
        gpa,
        arena,
        std.testing.io,
        "bad_query.c",
        "int broken( {\n",
        .{},
        .{},
        .tokens,
    );
    try std.testing.expect(token_only == .data);
}
