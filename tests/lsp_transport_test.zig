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

fn openMessage(arena: std.mem.Allocator, uri: []const u8, version: i64, text: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.print(arena, ",\"languageId\":\"c\",\"version\":{d},\"text\":", .{version});
    try appendJsonString(arena, &output, text);
    try output.appendSlice(arena, "}}}");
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

fn readSingle(
    arena: std.mem.Allocator,
    root: []const u8,
    name: []const u8,
    data: []const u8,
    limits: crucible.LspTransport.Limits,
) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ root, name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    var file = try std.Io.Dir.cwd().openFile(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    var reader = crucible.LspTransport.Reader.init(std.testing.io, file, limits);
    return try reader.read(arena, null);
}

test "content-length framing roundtrips and rejects malformed frames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const limits = crucible.LspTransport.Limits{ .max_content_bytes = 64 };

    const first = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}";
    const second = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}";
    var framed: std.ArrayList(u8) = .empty;
    try crucible.LspTransport.appendFrame(arena, &framed, first, limits);
    try crucible.LspTransport.appendFrame(arena, &framed, second, limits);
    const input_path = try std.fs.path.join(arena, &.{ root, "input.frames" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = input_path, .data = framed.items });
    var input_file = try std.Io.Dir.cwd().openFile(std.testing.io, input_path, .{});
    defer input_file.close(std.testing.io);
    var reader = crucible.LspTransport.Reader.init(std.testing.io, input_file, limits);
    try std.testing.expectEqualStrings(first, (try reader.read(arena, null)).?);
    try std.testing.expectEqualStrings(second, (try reader.read(arena, null)).?);
    try std.testing.expect((try reader.read(arena, null)) == null);

    const output_path = try std.fs.path.join(arena, &.{ root, "output.frames" });
    const output_file = try std.Io.Dir.cwd().createFile(std.testing.io, output_path, .{});
    try crucible.LspTransport.writeFrame(std.testing.io, output_file, first, limits);
    try crucible.LspTransport.writeFrame(std.testing.io, output_file, second, limits);
    output_file.close(std.testing.io);
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, output_path, arena, .limited(4096));
    try std.testing.expectEqualSlices(u8, framed.items, written);

    const mixed_header = "content-length: 2\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{}";
    try std.testing.expectEqualStrings("{}", (try readSingle(arena, root, "mixed.frames", mixed_header, limits)).?);
    try std.testing.expect(try readSingle(arena, root, "empty.frames", "", limits) == null);
    try std.testing.expectError(
        error.InvalidHeader,
        readSingle(arena, root, "missing.frames", "Content-Type: x\r\n\r\n{}", limits),
    );
    try std.testing.expectError(
        error.InvalidHeader,
        readSingle(arena, root, "duplicate.frames", "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}", limits),
    );
    try std.testing.expectError(
        error.InvalidHeader,
        readSingle(arena, root, "number.frames", "Content-Length: nope\r\n\r\n{}", limits),
    );
    try std.testing.expectError(
        error.InvalidHeader,
        readSingle(arena, root, "line.frames", "Broken\r\n\r\n{}", limits),
    );
    try std.testing.expectError(
        error.MessageTooLarge,
        readSingle(arena, root, "large.frames", "Content-Length: 64\r\n\r\n{}", .{ .max_content_bytes = 8 }),
    );
    try std.testing.expectError(
        error.HeaderTooLarge,
        readSingle(
            arena,
            root,
            "header.frames",
            "Content-Length: 2\r\nX-Padding: aaaaaaaaaaaaaaaaaaaa\r\n\r\n{}",
            .{ .max_header_bytes = 32 },
        ),
    );
    try std.testing.expectError(
        error.UnexpectedEof,
        readSingle(arena, root, "truncated-content.frames", "Content-Length: 5\r\n\r\n{}", limits),
    );
    try std.testing.expectError(
        error.UnexpectedEof,
        readSingle(arena, root, "truncated-header.frames", "Content-Length: 2\r\n", limits),
    );
    try std.testing.expectError(
        error.MessageTooLarge,
        crucible.LspTransport.encodeFrame(arena, "0123456789", .{ .max_content_bytes = 4 }),
    );
}

test "framed sessions isolate workspaces and bounded shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "ws-a");
    try tmp.dir.createDirPath(std.testing.io, "ws-b");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const workspace_a = try std.fs.path.join(arena, &.{ root, "ws-a" });
    const workspace_b = try std.fs.path.join(arena, &.{ root, "ws-b" });
    const uri_a = try std.fmt.allocPrint(arena, "file://{s}/main.c", .{workspace_a});
    const uri_b = try std.fmt.allocPrint(arena, "file://{s}/main.c", .{workspace_b});
    const config = crucible.LspConfig{
        .limits = .{
            .max_documents = 2,
            .max_document_bytes = 128,
            .max_total_bytes = 256,
            .max_message_bytes = 4096,
            .max_active_requests = 4,
        },
    };
    const frame_limits = crucible.LspTransport.Limits{ .max_content_bytes = 4096 };

    var session_a = try crucible.LspSession.init(gpa, std.testing.io, workspace_a, config);
    defer session_a.deinit();
    var session_b = try crucible.LspSession.init(gpa, std.testing.io, workspace_b, config);
    defer session_b.deinit();
    try std.testing.expectEqualStrings(workspace_a, session_a.root());
    try std.testing.expectEqualStrings(workspace_b, session_b.root());

    const source = "#warning \"framed warning\"\nint value = 1;\n";
    const initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{}}}";
    const opened = try openMessage(arena, uri_a, 1, source);
    const query_a = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"crucible/query\",\"params\":{{\"uri\":\"{s}\",\"kind\":\"tokens\"}}}}",
        .{uri_a},
    );
    const query_b = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"crucible/query\",\"params\":{{\"uri\":\"{s}\",\"kind\":\"tokens\"}}}}",
        .{uri_b},
    );
    const outside = try openMessage(arena, uri_b, 1, "int b;\n");
    const cancel_unknown =
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":999}}";
    const shutdown = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":null}";
    const exit = "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}";
    const extra = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"crucible/stats\"}";

    var input: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ initialize, opened, query_a, outside, cancel_unknown, shutdown, exit, extra }) |message| {
        try crucible.LspTransport.appendFrame(arena, &input, message, frame_limits);
    }
    const input_path = try std.fs.path.join(arena, &.{ root, "session-input.frames" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = input_path, .data = input.items });
    var input_file = try std.Io.Dir.cwd().openFile(std.testing.io, input_path, .{});
    defer input_file.close(std.testing.io);
    var input_reader = crucible.LspTransport.Reader.init(std.testing.io, input_file, frame_limits);

    const output_path = try std.fs.path.join(arena, &.{ root, "session-output.frames" });
    const output_file = try std.Io.Dir.cwd().createFile(std.testing.io, output_path, .{});
    var output_open = true;
    defer if (output_open) output_file.close(std.testing.io);
    while (true) {
        const outcome = try session_a.handleFrame(arena, &input_reader, null);
        switch (outcome) {
            .end => break,
            .no_response => {},
            .response => |bytes| try crucible.LspTransport.writeFrame(std.testing.io, output_file, bytes, frame_limits),
        }
    }
    try std.testing.expect(session_a.isClosed());
    try std.testing.expectEqual(@as(usize, 0), session_a.activeRequestCount());
    try std.testing.expectEqual(@as(usize, 0), session_a.stats().documents);
    try std.testing.expectEqual(@as(usize, 0), session_a.stats().source_bytes);
    try std.testing.expectEqual(@as(usize, 0), session_a.stats().revisions);
    try std.testing.expect(try session_a.handleMessage(arena, extra, null) == null);
    const remaining = (try input_reader.read(arena, null)).?;
    try std.testing.expect(hasText(remaining, "\"id\":5"));
    try std.testing.expect((try input_reader.read(arena, null)) == null);

    output_file.close(std.testing.io);
    output_open = false;
    var output_read_file = try std.Io.Dir.cwd().openFile(std.testing.io, output_path, .{});
    defer output_read_file.close(std.testing.io);
    var output_reader = crucible.LspTransport.Reader.init(std.testing.io, output_read_file, frame_limits);
    const frames = try arena.alloc([]const u8, 5);
    for (frames) |*frame| frame.* = (try output_reader.read(arena, null)).?;
    try std.testing.expect((try output_reader.read(arena, null)) == null);

    const init_result = try responseResult(arena, frames[0]);
    try std.testing.expect(init_result == .object);
    try std.testing.expect(init_result.object.get("capabilities") != null);
    const open_params = try diagnosticNotification(arena, frames[1]);
    try std.testing.expectEqualStrings(uri_a, open_params.get("uri").?.string);
    const open_items = open_params.get("diagnostics").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), open_items.len);
    try std.testing.expect(hasText(open_items[0].object.get("message").?.string, "framed warning"));
    const query_result = try responseResult(arena, frames[2]);
    try std.testing.expectEqual(@as(i64, 1), query_result.object.get("revision").?.integer);
    try std.testing.expect(!query_result.object.get("failed").?.bool);
    try std.testing.expect(query_result.object.get("data").? == .object);
    const outside_params = try diagnosticNotification(arena, frames[3]);
    try std.testing.expectEqualStrings(uri_b, outside_params.get("uri").?.string);
    const outside_items = outside_params.get("diagnostics").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), outside_items.len);
    try std.testing.expectEqualStrings("workspace", outside_items[0].object.get("code").?.string);
    try std.testing.expect(hasText(outside_items[0].object.get("message").?.string, "outside workspace"));
    try std.testing.expect(try responseResult(arena, frames[4]) == .null);

    const cancel_input_path = try std.fs.path.join(arena, &.{ root, "cancel-input.frames" });
    var cancel_input: std.ArrayList(u8) = .empty;
    try crucible.LspTransport.appendFrame(arena, &cancel_input, query_b, frame_limits);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = cancel_input_path, .data = cancel_input.items });
    var cancel_file = try std.Io.Dir.cwd().openFile(std.testing.io, cancel_input_path, .{});
    defer cancel_file.close(std.testing.io);
    var cancel_reader = crucible.LspTransport.Reader.init(std.testing.io, cancel_file, frame_limits);
    var cancel: crucible.Cancel = .{};
    const cancelled = cancel.handle();
    cancel.cancel();
    try std.testing.expectError(error.Cancelled, cancel_reader.read(arena, cancelled));
    const cancel_payload = (try cancel_reader.read(arena, null)).?;
    const source_b = "int b;\n";
    const cancel_write = (try session_b.handleMessage(arena, try openMessage(arena, uri_b, 1, source_b), null)).?;
    _ = try diagnosticNotification(arena, cancel_write);
    const cancel_response = (try session_b.handleMessage(arena, cancel_payload, cancelled)).?;
    try std.testing.expectEqual(@as(i64, -32800), (try responseError(arena, cancel_response)).get("code").?.integer);
    try std.testing.expectEqual(@as(usize, 1), session_b.stats().documents);
    try std.testing.expectEqual(source_b.len, session_b.stats().source_bytes);
    try std.testing.expectEqual(@as(usize, 1), session_b.stats().revisions);

    const outside_b = (try session_b.handleMessage(arena, try openMessage(arena, uri_a, 1, "int a;\n"), null)).?;
    const outside_b_params = try diagnosticNotification(arena, outside_b);
    try std.testing.expectEqualStrings("workspace", outside_b_params.get("diagnostics").?.array.items[0].object.get("code").?.string);
    try std.testing.expectEqual(@as(usize, 1), session_b.stats().documents);
}
