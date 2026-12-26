const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn appendJsonString(arena: std.mem.Allocator, output: *std.ArrayList(u8), text: []const u8) !void {
    try output.append(arena, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try output.appendSlice(arena, "\\\""),
            '\\' => try output.appendSlice(arena, "\\\\"),
            '\n' => try output.appendSlice(arena, "\\n"),
            '\r' => try output.appendSlice(arena, "\\r"),
            '\t' => try output.appendSlice(arena, "\\t"),
            else => try output.append(arena, byte),
        }
    }
    try output.append(arena, '"');
}

fn openMessage(
    arena: std.mem.Allocator,
    uri: []const u8,
    version: i64,
    text: []const u8,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.print(arena, ",\"languageId\":\"c\",\"version\":{d},\"text\":", .{version});
    try appendJsonString(arena, &output, text);
    try output.appendSlice(arena, "}}}");
    return output.items;
}

fn fullChangeMessage(
    arena: std.mem.Allocator,
    uri: []const u8,
    version: i64,
    text: []const u8,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.print(arena, ",\"version\":{d}}},\"contentChanges\":[{{\"text\":", .{version});
    try appendJsonString(arena, &output, text);
    try output.appendSlice(arena, "}]}}");
    return output.items;
}

fn parseJson(arena: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

fn responseResult(arena: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    const root = try parseJson(arena, bytes);
    if (root != .object) return error.TestUnexpectedResult;
    return root.object.get("result") orelse error.TestUnexpectedResult;
}

fn responseError(arena: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    const root = try parseJson(arena, bytes);
    if (root != .object) return error.TestUnexpectedResult;
    const value = root.object.get("error") orelse return error.TestUnexpectedResult;
    if (value != .object) return error.TestUnexpectedResult;
    return value.object;
}

fn diagnosticNotification(arena: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    const root = try parseJson(arena, bytes);
    if (root != .object) return error.TestUnexpectedResult;
    const method = root.object.get("method") orelse return error.TestUnexpectedResult;
    if (method != .string or !std.mem.eql(u8, method.string, "textDocument/publishDiagnostics")) {
        return error.TestUnexpectedResult;
    }
    const params = root.object.get("params") orelse return error.TestUnexpectedResult;
    if (params != .object) return error.TestUnexpectedResult;
    return params.object;
}

fn hasText(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "lsp server publishes diagnostics and handles incremental edits" {
    const uri = "file:///tmp/lsp.c";
    const source = "#warning \"watch this\"\nint value(void) { return 1; }\n";
    var server = crucible.LspServer.init(gpa, std.testing.io, .{
        .limits = .{ .max_diagnostics = 4 },
    });
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const init_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":\"init-1\",\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}",
        null,
    )).?;
    const init_root = try parseJson(arena, init_response);
    const init_id = init_root.object.get("id").?;
    try std.testing.expect(init_id == .string);
    try std.testing.expectEqualStrings("init-1", init_id.string);
    const init_result = init_root.object.get("result").?;
    try std.testing.expect(init_result == .object);
    const capabilities = init_result.object.get("capabilities").?;
    try std.testing.expect(capabilities == .object);
    try std.testing.expectEqual(@as(i64, 2), capabilities.object.get("textDocumentSync").?.object.get("change").?.integer);
    try std.testing.expect(capabilities.object.get("diagnosticProvider") != null);
    try std.testing.expect(try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}", null) == null);

    const opened = (try server.handle(arena, try openMessage(arena, uri, 1, source), null)).?;
    const open_params = try diagnosticNotification(arena, opened);
    try std.testing.expectEqualStrings(uri, open_params.get("uri").?.string);
    try std.testing.expectEqual(@as(i64, 1), open_params.get("version").?.integer);
    const open_items = open_params.get("diagnostics").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), open_items.len);
    try std.testing.expectEqual(@as(i64, 2), open_items[0].object.get("severity").?.integer);
    try std.testing.expect(hasText(open_items[0].object.get("message").?.string, "watch this"));
    try std.testing.expectEqual(@as(i64, 0), open_items[0].object.get("range").?.object.get("start").?.object.get("line").?.integer);

    const diagnostic_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/lsp.c\"}}}",
        null,
    )).?;
    const diagnostic_result = try responseResult(arena, diagnostic_response);
    try std.testing.expectEqualStrings("full", diagnostic_result.object.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 1), diagnostic_result.object.get("items").?.array.items.len);

    const query_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/lsp.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    const query_result = try responseResult(arena, query_response);
    try std.testing.expectEqual(@as(i64, 1), query_result.object.get("revision").?.integer);
    try std.testing.expectEqual(@as(usize, 64), query_result.object.get("digest").?.string.len);
    try std.testing.expect(!query_result.object.get("failed").?.bool);
    try std.testing.expectEqual(@as(usize, 1), query_result.object.get("warnings").?.array.items.len);
    try std.testing.expect(query_result.object.get("data").? == .object);
    try std.testing.expectEqualStrings("tokens", query_result.object.get("data").?.object.get("kind").?.string);

    const incremental =
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/lsp.c\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":1,\"character\":25},\"end\":{\"line\":1,\"character\":26}},\"text\":\"2\"}]}}";
    const changed = (try server.handle(arena, incremental, null)).?;
    const changed_params = try diagnosticNotification(arena, changed);
    try std.testing.expectEqual(@as(i64, 2), changed_params.get("version").?.integer);
    try std.testing.expectEqual(@as(usize, 1), changed_params.get("diagnostics").?.array.items.len);

    const query_two = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/lsp.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    const query_two_result = try responseResult(arena, query_two);
    try std.testing.expectEqual(@as(i64, 2), query_two_result.object.get("revision").?.integer);
    try std.testing.expect(hasText(query_two, "\"text\":\"2\""));

    const broken_source = "int broken( {\n";
    const broken_changed = (try server.handle(arena, try fullChangeMessage(arena, uri, 3, broken_source), null)).?;
    const broken_params = try diagnosticNotification(arena, broken_changed);
    const broken_items = broken_params.get("diagnostics").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), broken_items.len);
    try std.testing.expectEqual(@as(i64, 1), broken_items[0].object.get("severity").?.integer);
    try std.testing.expect(broken_items[0].object.get("message").?.string.len > 0);

    const broken_query = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/lsp.c\",\"kind\":\"ast\"}}",
        null,
    )).?;
    const broken_result = try responseResult(arena, broken_query);
    try std.testing.expect(broken_result.object.get("failed").?.bool);
    try std.testing.expect(broken_result.object.get("diagnostic").? == .object);
    try std.testing.expectEqual(@as(i64, 1), broken_result.object.get("diagnostic").?.object.get("line").?.integer);
    try std.testing.expect(broken_result.object.get("data").? == .null);

    const closed = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/lsp.c\"}}}",
        null,
    )).?;
    const close_params = try diagnosticNotification(arena, closed);
    try std.testing.expectEqual(@as(usize, 0), close_params.get("diagnostics").?.array.items.len);
    try std.testing.expect(close_params.get("version") == null);

    const missing = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/lsp.c\"}}}",
        null,
    )).?;
    const missing_error = try responseError(arena, missing);
    try std.testing.expectEqual(@as(i64, -32602), missing_error.get("code").?.integer);

    const stats = server.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.documents);
    try std.testing.expectEqual(@as(usize, 0), stats.source_bytes);
    try std.testing.expectEqual(@as(usize, 0), stats.revisions);

    const shutdown = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"shutdown\",\"params\":null}",
        null,
    )).?;
    try std.testing.expect(try responseResult(arena, shutdown) == .null);
    try std.testing.expect(try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}", null) == null);
    try std.testing.expect(try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"crucible/stats\"}",
        null,
    ) == null);
}

test "lsp server applies UTF16 edits and bounds retained revisions" {
    const uri = "file:///tmp/utf.c";
    const source = "/* 😀 */ int value = 1;\n";
    var server = crucible.LspServer.init(gpa, std.testing.io, .{
        .limits = .{
            .max_revisions = 2,
            .max_document_bytes = 96,
            .max_total_bytes = 192,
        },
    });
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try server.handle(arena, try openMessage(arena, uri, 1, source), null)).?;
    try std.testing.expectEqual(source.len, server.stats().source_bytes);

    const edit_one =
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/utf.c\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":21},\"end\":{\"line\":0,\"character\":22}},\"text\":\"2\"}]}}";
    const changed_one = (try server.handle(arena, edit_one, null)).?;
    const params_one = try diagnosticNotification(arena, changed_one);
    try std.testing.expectEqual(@as(usize, 0), params_one.get("diagnostics").?.array.items.len);
    const query_two = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/utf.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expect(hasText(query_two, "\"text\":\"2\""));
    try std.testing.expect(hasText(query_two, "\"revision\":2"));
    try std.testing.expect(server.stats().revisions <= 2);

    const edit_two =
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/utf.c\",\"version\":3},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":21},\"end\":{\"line\":0,\"character\":22}},\"text\":\"3\"}]}}";
    _ = (try server.handle(arena, edit_two, null)).?;
    const query_three = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/utf.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expect(hasText(query_three, "\"text\":\"3\""));
    try std.testing.expect(hasText(query_three, "\"revision\":3"));
    try std.testing.expect(server.stats().revisions <= 2);

    const invalid_range =
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/utf.c\",\"version\":4},\"contentChanges\":[{\"range\":{\"start\":{\"line\":99,\"character\":0},\"end\":{\"line\":99,\"character\":0}},\"text\":\"x\"}]}}";
    try std.testing.expect(try server.handle(arena, invalid_range, null) == null);
    const query_stable = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/utf.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expect(hasText(query_stable, "\"revision\":3"));
    try std.testing.expect(hasText(query_stable, "\"text\":\"3\""));
}

test "lsp server enforces bounded documents, bytes, messages, and diagnostics" {
    const uri_a = "file:///tmp/lsp-a.c";
    const uri_b = "file:///tmp/lsp-b.c";
    const uri_c = "file:///tmp/lsp-c.c";
    const source_a = "#warning \"one\"\n#warning \"two\"\nint a;\n";
    const source_b = "int b;\n";
    const source_c = "int c;\n";
    var server = crucible.LspServer.init(gpa, std.testing.io, .{
        .limits = .{
            .max_documents = 2,
            .max_document_bytes = 96,
            .max_total_bytes = 60,
            .max_revisions = 2,
            .max_diagnostics = 1,
            .max_message_bytes = 512,
        },
    });
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const opened_a = (try server.handle(arena, try openMessage(arena, uri_a, 1, source_a), null)).?;
    const params_a = try diagnosticNotification(arena, opened_a);
    try std.testing.expectEqual(@as(usize, 1), params_a.get("diagnostics").?.array.items.len);

    _ = (try server.handle(arena, try openMessage(arena, uri_b, 1, source_b), null)).?;
    const query_b = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/lsp-b.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expect(try responseResult(arena, query_b) == .object);

    const opened_c = (try server.handle(arena, try openMessage(arena, uri_c, 1, source_c), null)).?;
    const params_c = try diagnosticNotification(arena, opened_c);
    try std.testing.expectEqualStrings(uri_c, params_c.get("uri").?.string);
    const stats = server.stats();
    try std.testing.expectEqual(@as(usize, 2), stats.documents);
    try std.testing.expectEqual(source_b.len + source_c.len, stats.source_bytes);
    try std.testing.expect(stats.revisions <= 4);

    const evicted = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/lsp-a.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expectEqual(@as(i64, -32602), (try responseError(arena, evicted)).get("code").?.integer);

    const oversized_source = "int aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;";
    const oversized = (try server.handle(arena, try openMessage(arena, "file:///tmp/lsp-big.c", 1, oversized_source), null)).?;
    const oversized_params = try diagnosticNotification(arena, oversized);
    const oversized_items = oversized_params.get("diagnostics").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), oversized_items.len);
    try std.testing.expectEqualStrings("limit", oversized_items[0].object.get("code").?.string);
    try std.testing.expectEqual(@as(usize, 2), server.stats().documents);

    var oversized_message: std.ArrayList(u8) = .empty;
    try oversized_message.appendNTimes(arena, ' ', 600);
    const message_error = (try server.handle(arena, oversized_message.items, null)).?;
    const message_error_object = try responseError(arena, message_error);
    try std.testing.expectEqual(@as(i64, -32600), message_error_object.get("code").?.integer);

    var byte_server = crucible.LspServer.init(gpa, std.testing.io, .{
        .limits = .{
            .max_documents = 8,
            .max_document_bytes = 12,
            .max_total_bytes = 12,
        },
    });
    defer byte_server.deinit();
    _ = (try byte_server.handle(arena, try openMessage(arena, "file:///tmp/bytes-a.c", 1, "int a;\n"), null)).?;
    try std.testing.expectEqual(@as(usize, 1), byte_server.stats().documents);
    _ = (try byte_server.handle(arena, try openMessage(arena, "file:///tmp/bytes-b.c", 1, "int b;\n"), null)).?;
    try std.testing.expectEqual(@as(usize, 1), byte_server.stats().documents);
    try std.testing.expectEqual(@as(usize, 7), byte_server.stats().source_bytes);
}

test "lsp server rejects cancelled work and malformed protocol messages" {
    const uri = "file:///tmp/cancel.c";
    var server = crucible.LspServer.init(gpa, std.testing.io, .{});
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try server.handle(arena, try openMessage(arena, uri, 1, "int value = 1;\n"), null)).?;

    var cancel: crucible.Cancel = .{};
    const cancelled = cancel.handle();
    cancel.cancel();
    const cancelled_query = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/cancel.c\",\"kind\":\"tokens\"}}",
        cancelled,
    )).?;
    const cancelled_error = try responseError(arena, cancelled_query);
    try std.testing.expectEqual(@as(i64, -32800), cancelled_error.get("code").?.integer);
    try std.testing.expect(server.stats().revisions == 1);

    const cancelled_change = try server.handle(
        arena,
        try fullChangeMessage(arena, uri, 2, "int value = 2;\n"),
        cancelled,
    );
    try std.testing.expect(cancelled_change == null);
    try std.testing.expectEqual(@as(usize, 15), server.stats().source_bytes);
    try std.testing.expect(server.stats().revisions == 1);

    const cancelled_diagnostic = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/cancel.c\"}}}",
        cancelled,
    )).?;
    try std.testing.expectEqual(@as(i64, -32800), (try responseError(arena, cancelled_diagnostic)).get("code").?.integer);

    try std.testing.expect(try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":1}}",
        null,
    ) == null);

    const unknown = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"unknown/method\",\"params\":{}}",
        null,
    )).?;
    try std.testing.expectEqual(@as(i64, -32601), (try responseError(arena, unknown)).get("code").?.integer);

    const parse_error = (try server.handle(arena, "{", null)).?;
    try std.testing.expectEqual(@as(i64, -32700), (try responseError(arena, parse_error)).get("code").?.integer);
    const invalid_request = (try server.handle(arena, "[]", null)).?;
    try std.testing.expectEqual(@as(i64, -32600), (try responseError(arena, invalid_request)).get("code").?.integer);

    const stats_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"crucible/stats\"}",
        null,
    )).?;
    const stats_result = try responseResult(arena, stats_response);
    try std.testing.expectEqual(@as(i64, 1), stats_result.object.get("documents").?.integer);
    try std.testing.expectEqual(@as(i64, 1), stats_result.object.get("revisions").?.integer);

    const query_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/cancel.c\",\"kind\":\"tokens\"}}",
        null,
    )).?;
    try std.testing.expect(hasText(query_response, "\"text\":\"1\""));
}

const Worker = struct {
    server: *crucible.LspServer,
    arena: *std.heap.ArenaAllocator,
    message: []const u8,
    response: ?[]const u8 = null,

    fn run(self: *Worker) void {
        self.response = self.server.handle(self.arena.allocator(), self.message, null) catch null;
    }
};

fn waitActiveRequests(server: *crucible.LspServer, expected: usize) !void {
    var spins: usize = 0;
    while (server.activeRequestCount() < expected) : (spins += 1) {
        if (spins > 20_000_000) return error.TestTimeout;
        std.Thread.yield() catch {};
    }
}

test "lsp server cancels active requests by id and enforces the active bound" {
    const uri = "file:///tmp/cancel-active.c";
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..30_000) |_| try source.appendSlice(gpa, "long v;\n");

    var server = crucible.LspServer.init(gpa, std.testing.io, .{
        .limits = .{ .max_active_requests = 2 },
    });
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try server.handle(arena, try openMessage(arena, uri, 1, source.items), null)).?;

    const query_message =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/cancel-active.c\",\"kind\":\"tokens\"}}";
    var query_arena = std.heap.ArenaAllocator.init(gpa);
    defer query_arena.deinit();
    var query_worker = Worker{ .server = &server, .arena = &query_arena, .message = query_message };
    const query_thread = try std.Thread.spawn(.{}, Worker.run, .{&query_worker});
    var query_joined = false;
    defer if (!query_joined) query_thread.join();
    try waitActiveRequests(&server, 1);

    const shutdown_message =
        "{\"jsonrpc\":\"2.0\",\"id\":\"stop\",\"method\":\"shutdown\",\"params\":null}";
    var shutdown_arena = std.heap.ArenaAllocator.init(gpa);
    defer shutdown_arena.deinit();
    var shutdown_worker = Worker{ .server = &server, .arena = &shutdown_arena, .message = shutdown_message };
    const shutdown_thread = try std.Thread.spawn(.{}, Worker.run, .{&shutdown_worker});
    var shutdown_joined = false;
    defer if (!shutdown_joined) shutdown_thread.join();
    try waitActiveRequests(&server, 2);

    const overloaded = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"crucible/stats\"}",
        null,
    )).?;
    try std.testing.expectEqual(@as(i64, -32000), (try responseError(arena, overloaded)).get("code").?.integer);

    try std.testing.expect(try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":\"stop\"}}",
        null,
    ) == null);
    try std.testing.expect(try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":1}}",
        null,
    ) == null);
    try std.testing.expect(try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":\"missing\"}}",
        null,
    ) == null);

    shutdown_thread.join();
    shutdown_joined = true;
    query_thread.join();
    query_joined = true;
    const query_response = query_worker.response orelse return error.TestUnexpectedResult;
    const shutdown_response = shutdown_worker.response orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, -32800), (try responseError(arena, query_response)).get("code").?.integer);
    try std.testing.expectEqual(@as(i64, -32800), (try responseError(arena, shutdown_response)).get("code").?.integer);
    try std.testing.expectEqual(@as(usize, 0), server.activeRequestCount());

    const stats = server.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.documents);
    try std.testing.expectEqual(source.items.len, stats.source_bytes);
    try std.testing.expectEqual(@as(usize, 1), stats.revisions);

    const stats_response = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"crucible/stats\"}",
        null,
    )).?;
    const stats_result = try responseResult(arena, stats_response);
    try std.testing.expectEqual(@as(i64, 1), stats_result.object.get("documents").?.integer);
    const unchanged = (try server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":89,\"method\":\"crucible/query\",\"params\":{\"uri\":\"file:///tmp/cancel-active.c\",\"kind\":\"ast\"}}",
        null,
    )).?;
    const unchanged_result = try responseResult(arena, unchanged);
    try std.testing.expectEqual(@as(i64, 1), unchanged_result.object.get("revision").?.integer);
    try std.testing.expect(!unchanged_result.object.get("failed").?.bool);

    var zero_server = crucible.LspServer.init(gpa, std.testing.io, .{ .limits = .{ .max_active_requests = 0 } });
    defer zero_server.deinit();
    const rejected = (try zero_server.handle(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
        null,
    )).?;
    try std.testing.expectEqual(@as(i64, -32000), (try responseError(arena, rejected)).get("code").?.integer);
}
