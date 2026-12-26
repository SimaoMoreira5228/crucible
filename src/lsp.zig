const std = @import("std");
const tooling = @import("tooling.zig");
const cancel_mod = @import("cancel.zig");

pub const protocol_version = "0.1.0";

pub const Limits = struct {
    max_documents: usize = 64,
    max_document_bytes: usize = 64 * 1024 * 1024,
    max_total_bytes: usize = 256 * 1024 * 1024,
    max_revisions: usize = 4,
    max_diagnostics: usize = 512,
    max_message_bytes: usize = 8 * 1024 * 1024,
    max_active_requests: usize = 64,
};

pub const Config = struct {
    limits: Limits = .{},
    options: tooling.Options = .{},
    settings: tooling.Settings = .{},
    workspace_root: ?[]const u8 = null,
    supported_protocol_version: ?u32 = null,
};

pub const Stats = struct {
    documents: usize,
    source_bytes: usize,
    revisions: usize,
};

const Document = struct {
    uri: []u8,
    path: []u8,
    store: tooling.Store,
    version: i64,
    last_used: u64,
    source_bytes: usize,

    fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        self.store.deinit();
        gpa.free(self.uri);
        gpa.free(self.path);
    }
};

const protocol = @import("lsp/protocol.zig");
const Payload = protocol.Payload;

const RegisteredRequest = struct {
    key: []const u8,
    cancel: *cancel_mod.Cancel,
    token: cancel_mod.Cancellation,
};

const RequestError = error{
    InvalidParams,
    UnknownDocument,
    Cancelled,
    UnsupportedProtocolVersion,
    OutOfMemory,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    limits: Limits,
    options: tooling.Options,
    settings: tooling.Settings,
    workspace_root: ?[]const u8,
    supported_protocol_version: ?u32,
    documents: std.StringHashMapUnmanaged(Document) = .empty,
    active_requests: std.StringHashMapUnmanaged(*cancel_mod.Cancel) = .empty,
    active_mutex: std.Io.Mutex = .init,
    total_bytes: usize = 0,
    tick: u64 = 0,
    initialized: bool = false,
    shutdown_requested: bool = false,
    exited: bool = false,
    mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) Server {
        return .{
            .gpa = gpa,
            .io = io,
            .limits = config.limits,
            .options = config.options,
            .settings = config.settings,
            .workspace_root = config.workspace_root,
            .supported_protocol_version = config.supported_protocol_version,
        };
    }

    pub fn deinit(self: *Server) void {
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| document.deinit(self.gpa);
        self.documents.deinit(self.gpa);
        var active = self.active_requests.iterator();
        while (active.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.destroy(entry.value_ptr.*);
        }
        self.active_requests.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn activeRequestCount(self: *Server) usize {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        return self.active_requests.count();
    }

    pub fn isExited(self: *Server) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.exited;
    }

    pub fn stats(self: *Server) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var revisions: usize = 0;
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| revisions += document.store.revisionCount();
        return .{
            .documents = self.documents.count(),
            .source_bytes = self.total_bytes,
            .revisions = revisions,
        };
    }

    pub fn handle(
        self: *Server,
        arena: std.mem.Allocator,
        message: []const u8,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        if (message.len > self.limits.max_message_bytes) {
            return try protocol.encodeError(arena, null, -32600, "message too large");
        }
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, message, .{}) catch {
            return try protocol.encodeError(arena, null, -32700, "parse error");
        };
        if (parsed != .object) return try protocol.encodeError(arena, null, -32600, "invalid request");
        const object = parsed.object;
        const jsonrpc = jsonString(object, "jsonrpc") orelse return try protocol.encodeError(arena, object.get("id"), -32600, "invalid request");
        if (!std.mem.eql(u8, jsonrpc, "2.0")) {
            return try protocol.encodeError(arena, object.get("id"), -32600, "invalid request");
        }
        const method = jsonString(object, "method") orelse return try protocol.encodeError(arena, object.get("id"), -32600, "invalid request");
        const params: std.json.Value = object.get("params") orelse .{ .null = {} };
        const id = object.get("id");

        if (std.mem.eql(u8, method, "$/cancelRequest")) {
            self.cancelActiveRequest(arena, params);
            return null;
        }
        if (id) |request_id| {
            if (cancel) |token| {
                token.check() catch return try protocol.encodeError(arena, request_id, -32800, "request cancelled");
            }
            const registered = self.registerActiveRequest(request_id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyActiveRequests => return try protocol.encodeError(arena, request_id, -32000, "too many active requests"),
            };
            defer if (registered) |request| self.unregisterActiveRequest(request);
            const request_cancel = if (registered) |request| request.token else cancel;
            if (request_cancel) |token| {
                token.check() catch return try protocol.encodeError(arena, request_id, -32800, "request cancelled");
            }
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.exited) return null;
            if (request_cancel) |token| {
                token.check() catch return try protocol.encodeError(arena, request_id, -32800, "request cancelled");
            }
            var payload = self.dispatchRequest(arena, method, params, request_cancel) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Cancelled => Payload{ .failed = .{ .code = -32800, .message = "request cancelled" } },
                error.UnknownDocument => Payload{ .failed = .{ .code = -32602, .message = "unknown document" } },
                error.InvalidParams => Payload{ .failed = .{ .code = -32602, .message = "invalid params" } },
                error.UnsupportedProtocolVersion => Payload{ .failed = .{ .code = -32001, .message = "unsupported protocol version" } },
            };
            if (request_cancel) |token| {
                token.check() catch {
                    payload = .{ .failed = .{ .code = -32800, .message = "request cancelled" } };
                };
            }
            if (cancel) |token| {
                token.check() catch {
                    payload = .{ .failed = .{ .code = -32800, .message = "request cancelled" } };
                };
            }
            return try protocol.encodeResponse(arena, request_id, payload);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.exited) return null;
        return try self.dispatchNotification(arena, method, params, cancel);
    }

    fn registerActiveRequest(self: *Server, id: std.json.Value) !?RegisteredRequest {
        const key = (try formatRequestKey(self.gpa, id)) orelse return null;
        errdefer self.gpa.free(key);
        const cancellation = try self.gpa.create(cancel_mod.Cancel);
        errdefer self.gpa.destroy(cancellation);
        cancellation.* = .{};
        const token = cancellation.handle();
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        if (self.active_requests.count() >= self.limits.max_active_requests) {
            return error.TooManyActiveRequests;
        }
        try self.active_requests.put(self.gpa, key, cancellation);
        return .{ .key = key, .cancel = cancellation, .token = token };
    }

    fn unregisterActiveRequest(self: *Server, request: RegisteredRequest) void {
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        if (self.active_requests.fetchRemove(request.key)) |_| {
            self.gpa.free(request.key);
            self.gpa.destroy(request.cancel);
        }
    }

    fn cancelActiveRequest(self: *Server, arena: std.mem.Allocator, params: std.json.Value) void {
        const object = paramsObject(params) orelse return;
        const id = object.get("id") orelse return;
        const key = (formatRequestKey(arena, id) catch return) orelse return;
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        if (self.active_requests.get(key)) |cancellation| cancellation.cancel();
    }

    fn dispatchRequest(
        self: *Server,
        arena: std.mem.Allocator,
        method: []const u8,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) RequestError!Payload {
        if (std.mem.eql(u8, method, "initialize")) {
            if (self.supported_protocol_version) |supported| {
                const requested = initializeProtocolVersion(params) orelse return error.UnsupportedProtocolVersion;
                if (requested != supported) return error.UnsupportedProtocolVersion;
            }
            self.initialized = true;
            return .{ .result = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2},\"diagnosticProvider\":{\"interFileDependencies\":false,\"workspaceDiagnostics\":false},\"experimental\":{\"crucibleQuery\":true}},\"serverInfo\":{\"name\":\"crucible\",\"version\":\"" ++ protocol_version ++ "\"},\"protocolVersion\":1}" };
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            self.shutdown_requested = true;
            return .{ .result = "null" };
        }
        if (self.shutdown_requested) return error.InvalidParams;
        if (std.mem.eql(u8, method, "textDocument/diagnostic")) {
            return .{ .result = try self.handleDiagnosticRequest(arena, params, cancel) };
        }
        if (std.mem.eql(u8, method, "crucible/query")) {
            return .{ .result = try self.handleQueryRequest(arena, params, cancel) };
        }
        if (std.mem.eql(u8, method, "crucible/stats")) {
            const current = self.statsLocked();
            return .{ .result = try std.fmt.allocPrint(arena, "{{\"documents\":{d},\"source_bytes\":{d},\"revisions\":{d}}}", .{
                current.documents,
                current.source_bytes,
                current.revisions,
            }) };
        }
        return .{ .failed = .{ .code = -32601, .message = "method not found" } };
    }

    fn dispatchNotification(
        self: *Server,
        arena: std.mem.Allocator,
        method: []const u8,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        if (std.mem.eql(u8, method, "initialized")) return null;
        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            return self.handleDidOpen(arena, params, cancel) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
        if (std.mem.eql(u8, method, "textDocument/didChange")) {
            return self.handleDidChange(arena, params, cancel) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
        if (std.mem.eql(u8, method, "textDocument/didClose")) {
            return self.handleDidClose(arena, params) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        if (std.mem.eql(u8, method, "exit")) {
            self.exited = true;
            self.clearDocumentsLocked();
            return null;
        }
        return null;
    }

    fn handleDidOpen(
        self: *Server,
        arena: std.mem.Allocator,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        if (cancel) |token| try token.check();
        const object = paramsObject(params) orelse return null;
        const document_value = object.get("textDocument") orelse return null;
        if (document_value != .object) return null;
        const document_object = document_value.object;
        const uri = jsonString(document_object, "uri") orelse return null;
        const text = jsonString(document_object, "text") orelse return null;
        const version = jsonInteger(document_object, "version") orelse 0;
        self.openDocumentLocked(uri, text, version) catch |err| switch (err) {
            error.SourceTooLarge, error.SessionLimit => return try protocol.encodeDocumentErrorNotification(arena, uri, version, "limit", "document exceeds tooling limits"),
            error.OutsideWorkspace => return try protocol.encodeDocumentErrorNotification(arena, uri, version, "workspace", "document is outside workspace"),
            error.OutOfMemory => return error.OutOfMemory,
        };
        return try self.publishDiagnosticsLocked(arena, uri, cancel);
    }

    fn handleDidChange(
        self: *Server,
        arena: std.mem.Allocator,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        if (cancel) |token| try token.check();
        const object = paramsObject(params) orelse return null;
        const document_value = object.get("textDocument") orelse return null;
        if (document_value != .object) return null;
        const document_object = document_value.object;
        const uri = jsonString(document_object, "uri") orelse return null;
        const version = jsonInteger(document_object, "version") orelse 0;
        const changes_value = object.get("contentChanges") orelse return null;
        if (changes_value != .array) return null;
        const document = self.documents.getPtr(uri) orelse return null;
        const snapshot = document.store.currentSnapshot() orelse return null;
        var buffer = try protocol.applyChanges(self.gpa, self.limits.max_document_bytes, snapshot.source(), changes_value.array.items, cancel);
        defer buffer.deinit(self.gpa);
        if (cancel) |token| try token.check();
        self.updateDocumentLocked(document, buffer.items, version) catch |err| switch (err) {
            error.SourceTooLarge, error.SessionLimit => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return try self.publishDiagnosticsLocked(arena, uri, cancel);
    }

    fn handleDidClose(
        self: *Server,
        arena: std.mem.Allocator,
        params: std.json.Value,
    ) !?[]const u8 {
        const object = paramsObject(params) orelse return null;
        const document_value = object.get("textDocument") orelse return null;
        if (document_value != .object) return null;
        const uri = jsonString(document_value.object, "uri") orelse return null;
        if (!self.removeDocumentLocked(uri)) return null;
        return try protocol.encodeEmptyDiagnosticsNotification(arena, uri);
    }

    fn handleDiagnosticRequest(
        self: *Server,
        arena: std.mem.Allocator,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) RequestError![]const u8 {
        const object = paramsObject(params) orelse return error.InvalidParams;
        const document_value = object.get("textDocument") orelse return error.InvalidParams;
        if (document_value != .object) return error.InvalidParams;
        const uri = jsonString(document_value.object, "uri") orelse return error.InvalidParams;
        const document = self.documents.getPtr(uri) orelse return error.UnknownDocument;
        self.touchLocked(document);
        const snapshot = document.store.currentSnapshot() orelse return error.UnknownDocument;
        const view = snapshot.ast(cancel) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => return error.OutOfMemory,
        };
        var output: std.ArrayList(u8) = .empty;
        try output.appendSlice(arena, "{\"kind\":\"full\",\"items\":[");
        var written: usize = 0;
        try protocol.appendDiagnostics(arena, &output, snapshot.source(), view, self.limits.max_diagnostics, &written);
        try output.appendSlice(arena, "]}");
        return output.items;
    }

    fn handleQueryRequest(
        self: *Server,
        arena: std.mem.Allocator,
        params: std.json.Value,
        cancel: ?cancel_mod.Cancellation,
    ) RequestError![]const u8 {
        const object = paramsObject(params) orelse return error.InvalidParams;
        const uri = jsonString(object, "uri") orelse return error.InvalidParams;
        const kind_text = jsonString(object, "kind") orelse return error.InvalidParams;
        const kind: tooling.Kind = if (std.mem.eql(u8, kind_text, "tokens"))
            .tokens
        else if (std.mem.eql(u8, kind_text, "ast"))
            .ast
        else
            return error.InvalidParams;
        const document = self.documents.getPtr(uri) orelse return error.UnknownDocument;
        self.touchLocked(document);
        const snapshot = document.store.currentSnapshot() orelse return error.UnknownDocument;
        const view = (if (kind == .tokens) snapshot.tokens(cancel) else snapshot.ast(cancel)) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => return error.OutOfMemory,
        };
        var output: std.ArrayList(u8) = .empty;
        try output.print(arena, "{{\"revision\":{d},\"digest\":\"", .{snapshot.revision()});
        const digest = std.fmt.bytesToHex(snapshot.digest(), .lower);
        try output.appendSlice(arena, &digest);
        try output.appendSlice(arena, "\",\"kind\":");
        try protocol.appendJsonString(arena, &output, kind_text);
        try output.appendSlice(arena, ",\"failed\":");
        try output.appendSlice(arena, if (view.diagnostic != null) "true" else "false");
        try output.appendSlice(arena, ",\"diagnostic\":");
        if (view.diagnostic) |diagnostic| {
            try protocol.appendDiagnosticObject(arena, &output, diagnostic.path, diagnostic.line, diagnostic.message);
        } else {
            try output.appendSlice(arena, "null");
        }
        try output.appendSlice(arena, ",\"warnings\":[");
        for (view.warnings, 0..) |warning, index| {
            if (index > 0) try output.append(arena, ',');
            try protocol.appendDiagnosticObject(arena, &output, warning.path, warning.line, warning.message);
        }
        try output.appendSlice(arena, "],\"includes\":[");
        for (view.includes, 0..) |include, index| {
            if (index > 0) try output.append(arena, ',');
            try protocol.appendJsonString(arena, &output, include);
        }
        try output.appendSlice(arena, "],\"data\":");
        if (view.data.len > 0) {
            try output.appendSlice(arena, view.data);
        } else {
            try output.appendSlice(arena, "null");
        }
        try output.append(arena, '}');
        return output.items;
    }

    fn openDocumentLocked(self: *Server, uri: []const u8, text: []const u8, version: i64) !void {
        if (text.len > self.limits.max_document_bytes or text.len > self.limits.max_total_bytes) {
            return error.SourceTooLarge;
        }
        if (self.limits.max_documents == 0) return error.SessionLimit;
        if (self.documents.contains(uri)) _ = self.removeDocumentLocked(uri);
        while (self.documents.count() >= self.limits.max_documents or
            self.total_bytes + text.len > self.limits.max_total_bytes)
        {
            const victim = self.leastRecentlyUsedLocked(uri) orelse return error.SessionLimit;
            _ = self.removeDocumentLocked(victim);
        }
        const owned_uri = try self.gpa.dupe(u8, uri);
        const path = pathFromUri(self.gpa, uri) catch |err| {
            self.gpa.free(owned_uri);
            return err;
        };
        if (self.workspace_root) |root| {
            const inside = pathInsideWorkspace(self.gpa, root, path) catch |err| {
                self.gpa.free(path);
                self.gpa.free(owned_uri);
                return err;
            };
            if (!inside) {
                self.gpa.free(path);
                self.gpa.free(owned_uri);
                return error.OutsideWorkspace;
            }
        }
        var document = Document{
            .uri = owned_uri,
            .path = path,
            .store = tooling.Store.initWithLimits(self.gpa, self.io, .{
                .max_revisions = @max(self.limits.max_revisions, 1),
                .max_source_bytes = self.limits.max_document_bytes,
            }),
            .version = version,
            .last_used = 0,
            .source_bytes = 0,
        };
        errdefer document.deinit(self.gpa);
        _ = document.store.update(document.path, text, self.options, self.settings) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SourceTooLarge => return error.SourceTooLarge,
        };
        document.source_bytes = text.len;
        self.touchLocked(&document);
        try self.documents.put(self.gpa, document.uri, document);
        self.total_bytes += text.len;
    }

    fn updateDocumentLocked(self: *Server, document: *Document, source: []const u8, version: i64) !void {
        if (source.len > self.limits.max_document_bytes or source.len > self.limits.max_total_bytes) {
            return error.SourceTooLarge;
        }
        while (self.total_bytes - document.source_bytes + source.len > self.limits.max_total_bytes) {
            const victim = self.leastRecentlyUsedLocked(document.uri) orelse return error.SessionLimit;
            _ = self.removeDocumentLocked(victim);
        }
        _ = document.store.update(document.path, source, self.options, self.settings) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SourceTooLarge => return error.SourceTooLarge,
        };
        self.total_bytes = self.total_bytes - document.source_bytes + source.len;
        document.source_bytes = source.len;
        document.version = version;
        self.touchLocked(document);
    }

    fn removeDocumentLocked(self: *Server, uri: []const u8) bool {
        if (self.documents.fetchRemove(uri)) |entry| {
            var document = entry.value;
            if (self.total_bytes >= document.source_bytes) {
                self.total_bytes -= document.source_bytes;
            } else {
                self.total_bytes = 0;
            }
            document.deinit(self.gpa);
            return true;
        }
        return false;
    }

    fn leastRecentlyUsedLocked(self: *Server, skip_uri: []const u8) ?[]const u8 {
        var victim_uri: ?[]const u8 = null;
        var victim_tick: u64 = std.math.maxInt(u64);
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| {
            if (std.mem.eql(u8, document.uri, skip_uri)) continue;
            if (document.last_used < victim_tick) {
                victim_tick = document.last_used;
                victim_uri = document.uri;
            }
        }
        return victim_uri;
    }

    fn touchLocked(self: *Server, document: *Document) void {
        self.tick += 1;
        document.last_used = self.tick;
    }

    fn publishDiagnosticsLocked(
        self: *Server,
        arena: std.mem.Allocator,
        uri: []const u8,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        const document = self.documents.getPtr(uri) orelse return null;
        self.touchLocked(document);
        const snapshot = document.store.currentSnapshot() orelse return null;
        const view = snapshot.ast(cancel) catch |err| switch (err) {
            error.Cancelled => return null,
            else => return err,
        };
        return try protocol.encodeDiagnosticsNotification(
            arena,
            uri,
            document.version,
            snapshot.source(),
            view,
            self.limits.max_diagnostics,
        );
    }

    fn clearDocumentsLocked(self: *Server) void {
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| document.deinit(self.gpa);
        self.documents.deinit(self.gpa);
        self.documents = .empty;
        self.total_bytes = 0;
    }

    fn statsLocked(self: *Server) Stats {
        var revisions: usize = 0;
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| revisions += document.store.revisionCount();
        return .{
            .documents = self.documents.count(),
            .source_bytes = self.total_bytes,
            .revisions = revisions,
        };
    }
};

fn formatRequestKey(gpa: std.mem.Allocator, id: std.json.Value) !?[]const u8 {
    var key: std.ArrayList(u8) = .empty;
    errdefer key.deinit(gpa);
    switch (id) {
        .integer => |number| try key.print(gpa, "n:{d}", .{number}),
        .number_string => |text| {
            try key.appendSlice(gpa, "n:");
            try key.appendSlice(gpa, text);
        },
        .string => |text| {
            try key.appendSlice(gpa, "s:");
            try key.appendSlice(gpa, text);
        },
        else => return null,
    }
    return try key.toOwnedSlice(gpa);
}

fn initializeProtocolVersion(params: std.json.Value) ?u32 {
    const object = paramsObject(params) orelse return null;
    const options = object.get("initializationOptions") orelse return null;
    if (options != .object) return null;
    const version_value = options.object.get("protocolVersion") orelse return null;
    if (version_value != .integer) return null;
    if (version_value.integer < 0 or version_value.integer > std.math.maxInt(u32)) return null;
    return @intCast(version_value.integer);
}

fn paramsObject(params: std.json.Value) ?std.json.ObjectMap {
    return switch (params) {
        .object => |object| object,
        else => null,
    };
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

fn pathInsideWorkspace(gpa: std.mem.Allocator, root: []const u8, path: []const u8) !bool {
    const normalized_root = try std.fs.path.resolveAlloc(gpa, &.{root});
    defer gpa.free(normalized_root);
    const normalized_path = try std.fs.path.resolveAlloc(gpa, &.{path});
    defer gpa.free(normalized_path);
    if (normalized_path.len <= normalized_root.len) return false;
    if (!std.mem.startsWith(u8, normalized_path, normalized_root)) return false;
    if (normalized_root[normalized_root.len - 1] == std.fs.path.sep) return true;
    return normalized_path[normalized_root.len] == std.fs.path.sep;
}

fn pathFromUri(gpa: std.mem.Allocator, uri: []const u8) ![]u8 {
    const prefix = "file://";
    if (std.mem.startsWith(u8, uri, prefix)) return gpa.dupe(u8, uri[prefix.len..]);
    return gpa.dupe(u8, uri);
}
