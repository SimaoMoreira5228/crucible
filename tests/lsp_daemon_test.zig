const std = @import("std");
const builtin = @import("builtin");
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

fn connect(path: []const u8) !std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(path);
    return address.connect(std.testing.io);
}

fn sendFrame(stream: std.Io.net.Stream, payload: []const u8, limits: crucible.LspTransport.Limits) !void {
    var buffer: [8192]u8 = undefined;
    var writer = stream.writer(std.testing.io, &buffer);
    try crucible.LspTransport.writeToWriter(&writer.interface, payload, limits);
}

fn readFrame(
    arena: std.mem.Allocator,
    reader: *std.Io.Reader,
    limits: crucible.LspTransport.Limits,
) ![]const u8 {
    return (try crucible.LspTransport.readFromReader(arena, reader, limits, null)) orelse
        return error.TestUnexpectedResult;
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
    const error_value = root.object.get("error") orelse return error.TestUnexpectedResult;
    if (error_value != .object) return error.TestUnexpectedResult;
    return error_value.object;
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

fn waitConnections(daemon: *crucible.LspDaemon.Daemon, expected: usize) !void {
    var spins: usize = 0;
    while (daemon.stats().connections != expected) : (spins += 1) {
        if (spins > 20_000_000) return error.TestTimeout;
        std.Thread.yield() catch {};
    }
}

test "local daemon serves framed isolated LSP sessions with protocol negotiation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const workspace = try std.fs.path.join(arena, &.{ root, "workspace" });
    const outside_workspace = try std.fs.path.join(arena, &.{ root, "outside" });
    const socket_path = try std.fs.path.join(arena, &.{ root, "run", "daemon.sock" });
    const uri = try std.fmt.allocPrint(arena, "file://{s}/main.c", .{workspace});
    const outside_uri = try std.fmt.allocPrint(arena, "file://{s}/other.c", .{outside_workspace});
    const frame_limits = crucible.LspTransport.Limits{ .max_content_bytes = 4096 };
    const config = crucible.LspDaemon.Config{
        .workspace_root = workspace,
        .socket_path = socket_path,
        .server = .{ .limits = .{ .max_message_bytes = 4096 } },
        .frame_limits = frame_limits,
        .max_queue = 16,
    };
    var daemon = try crucible.LspDaemon.Daemon.init(gpa, std.testing.io, config);
    var daemon_alive = true;
    defer if (daemon_alive) daemon.deinit();
    try std.testing.expectError(
        error.AddressInUse,
        crucible.LspDaemon.Daemon.init(gpa, std.testing.io, config),
    );
    if (builtin.os.tag != .windows) {
        const socket_stat = try std.Io.Dir.cwd().statFile(std.testing.io, socket_path, .{});
        try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, socket_stat.kind);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), socket_stat.permissions.toMode() & 0o777);
        const directory_path = std.fs.path.dirname(socket_path).?;
        const directory_stat = try std.Io.Dir.cwd().statFile(std.testing.io, directory_path, .{});
        try std.testing.expectEqual(std.Io.File.Kind.directory, directory_stat.kind);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), directory_stat.permissions.toMode() & 0o777);
    }
    try daemon.start();

    var stream = try connect(socket_path);
    var stream_closed = false;
    defer if (!stream_closed) stream.close(std.testing.io);
    var read_buffer: [8192]u8 = undefined;
    var stream_reader = stream.reader(std.testing.io, &read_buffer);

    const wrong_version =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{},\"initializationOptions\":{\"protocolVersion\":2}}}";
    try sendFrame(stream, wrong_version, frame_limits);
    const rejected = try readFrame(arena, &stream_reader.interface, frame_limits);
    try std.testing.expectEqual(@as(i64, -32001), (try responseError(arena, rejected)).get("code").?.integer);

    const init_message =
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"capabilities\":{},\"initializationOptions\":{\"protocolVersion\":1}}}";
    try sendFrame(stream, init_message, frame_limits);
    const initialized = try responseResult(arena, try readFrame(arena, &stream_reader.interface, frame_limits));
    try std.testing.expectEqual(@as(i64, 1), initialized.object.get("protocolVersion").?.integer);
    try std.testing.expect(initialized.object.get("capabilities") != null);

    try sendFrame(stream, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}", frame_limits);
    const source = "#warning \"daemon warning\"\nint value = 1;\n";
    try sendFrame(stream, try openMessage(arena, uri, 1, source), frame_limits);
    const open_params = try diagnosticNotification(arena, try readFrame(arena, &stream_reader.interface, frame_limits));
    try std.testing.expectEqualStrings(uri, open_params.get("uri").?.string);
    try std.testing.expectEqual(@as(usize, 1), open_params.get("diagnostics").?.array.items.len);
    const warning_message = open_params.get("diagnostics").?.array.items[0].object.get("message").?.string;
    try std.testing.expect(std.mem.indexOf(u8, warning_message, "daemon warning") != null);

    const query = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"crucible/query\",\"params\":{{\"uri\":\"{s}\",\"kind\":\"tokens\"}}}}",
        .{uri},
    );
    try sendFrame(stream, query, frame_limits);
    const query_result = try responseResult(arena, try readFrame(arena, &stream_reader.interface, frame_limits));
    try std.testing.expectEqual(@as(i64, 1), query_result.object.get("revision").?.integer);
    try std.testing.expect(!query_result.object.get("failed").?.bool);
    try std.testing.expect(query_result.object.get("data").? == .object);

    try sendFrame(stream, try openMessage(arena, outside_uri, 1, "int outside;\n"), frame_limits);
    const outside_params = try diagnosticNotification(arena, try readFrame(arena, &stream_reader.interface, frame_limits));
    try std.testing.expectEqualStrings(outside_uri, outside_params.get("uri").?.string);
    try std.testing.expectEqualStrings(
        "workspace",
        outside_params.get("diagnostics").?.array.items[0].object.get("code").?.string,
    );

    try sendFrame(stream, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":null}", frame_limits);
    try std.testing.expect(try responseResult(arena, try readFrame(arena, &stream_reader.interface, frame_limits)) == .null);
    try sendFrame(stream, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}", frame_limits);
    waitConnections(&daemon, 0) catch |err| {
        std.debug.print("daemon stats: connections={d} queued={d} completed={d} rejected={d}\n", .{
            daemon.stats().connections,
            daemon.stats().queued,
            daemon.stats().completed,
            daemon.stats().rejected,
        });
        return err;
    };
    const stats = daemon.stats();
    try std.testing.expect(stats.completed >= 7);
    try std.testing.expectEqual(@as(usize, 0), stats.queued);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected);
    stream.close(std.testing.io);
    stream_closed = true;

    daemon.deinit();
    daemon_alive = false;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, socket_path, .{}));
}

test "local daemon bounds queues and recovers stale sockets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const workspace = try std.fs.path.join(arena, &.{ root, "workspace" });
    const frame_limits = crucible.LspTransport.Limits{ .max_content_bytes = 4096 };

    const stale_path = try std.fs.path.join(arena, &.{ root, "stale", "daemon.sock" });
    const stale_parent = std.fs.path.dirname(stale_path).?;
    try std.Io.Dir.cwd().createDirPath(std.testing.io, stale_parent);
    const stale_address = try std.Io.net.UnixAddress.init(stale_path);
    var stale_listener = try stale_address.listen(std.testing.io, .{});
    stale_listener.deinit(std.testing.io);
    const stale_stat = try std.Io.Dir.cwd().statFile(std.testing.io, stale_path, .{});
    try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, stale_stat.kind);

    var recovered = try crucible.LspDaemon.Daemon.init(gpa, std.testing.io, .{
        .workspace_root = workspace,
        .socket_path = stale_path,
        .frame_limits = frame_limits,
    });
    var recovered_alive = true;
    defer if (recovered_alive) recovered.deinit();
    if (builtin.os.tag != .windows) {
        const stat = try std.Io.Dir.cwd().statFile(std.testing.io, stale_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    recovered.deinit();
    recovered_alive = false;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, stale_path, .{}));

    const occupied_path = try std.fs.path.join(arena, &.{ root, "occupied", "daemon.sock" });
    const occupied_parent = std.fs.path.dirname(occupied_path).?;
    try std.Io.Dir.cwd().createDirPath(std.testing.io, occupied_parent);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = occupied_path, .data = "not a socket" });
    try std.testing.expectError(
        error.SocketPathOccupied,
        crucible.LspDaemon.Daemon.init(gpa, std.testing.io, .{
            .workspace_root = workspace,
            .socket_path = occupied_path,
        }),
    );

    const queue_path = try std.fs.path.join(arena, &.{ root, "queue", "daemon.sock" });
    var queue_daemon = try crucible.LspDaemon.Daemon.init(gpa, std.testing.io, .{
        .workspace_root = workspace,
        .socket_path = queue_path,
        .frame_limits = frame_limits,
        .max_queue = 0,
    });
    var queue_alive = true;
    defer if (queue_alive) queue_daemon.deinit();
    try queue_daemon.start();
    var stream = try connect(queue_path);
    defer stream.close(std.testing.io);
    var read_buffer: [8192]u8 = undefined;
    var stream_reader = stream.reader(std.testing.io, &read_buffer);
    try sendFrame(
        stream,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"initializationOptions\":{\"protocolVersion\":1}}}",
        frame_limits,
    );
    const rejected = try readFrame(arena, &stream_reader.interface, frame_limits);
    try std.testing.expectEqual(@as(i64, -32000), (try responseError(arena, rejected)).get("code").?.integer);
    const queue_stats = queue_daemon.stats();
    try std.testing.expectEqual(@as(usize, 1), queue_stats.rejected);
    try std.testing.expectEqual(@as(usize, 0), queue_stats.completed);
    try std.testing.expectEqual(@as(usize, 0), queue_stats.queued);
    queue_daemon.deinit();
    queue_alive = false;
}
