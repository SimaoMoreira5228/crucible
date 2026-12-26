const std = @import("std");
const tooling = @import("../tooling.zig");
const cancel_mod = @import("../cancel.zig");

pub const Payload = union(enum) {
    result: []const u8,
    failed: struct {
        code: i32,
        message: []const u8,
    },
};

const Position = struct {
    line: usize,
    character: usize,
};

const Utf8Step = struct {
    len: usize,
    units: usize,
};

pub fn encodeResponse(arena: std.mem.Allocator, id: std.json.Value, payload: Payload) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendId(arena, &output, id);
    switch (payload) {
        .result => |result| {
            try output.appendSlice(arena, ",\"result\":");
            try output.appendSlice(arena, result);
        },
        .failed => |failure| {
            try output.print(arena, ",\"error\":{{\"code\":{d},\"message\":", .{failure.code});
            try appendJsonString(arena, &output, failure.message);
            try output.append(arena, '}');
        },
    }
    try output.append(arena, '}');
    return output.items;
}

pub fn encodeError(arena: std.mem.Allocator, id: ?std.json.Value, code: i32, message: []const u8) ![]const u8 {
    if (id) |request_id| {
        return encodeResponse(arena, request_id, .{ .failed = .{ .code = code, .message = message } });
    }
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":");
    try output.print(arena, "{d},\"message\":", .{code});
    try appendJsonString(arena, &output, message);
    try output.appendSlice(arena, "}}");
    return output.items;
}

fn appendId(arena: std.mem.Allocator, output: *std.ArrayList(u8), id: std.json.Value) !void {
    switch (id) {
        .null => try output.appendSlice(arena, "null"),
        .integer => |number| try output.print(arena, "{d}", .{number}),
        .number_string => |text| try output.appendSlice(arena, text),
        .string => |text| try appendJsonString(arena, output, text),
        else => try output.appendSlice(arena, "null"),
    }
}

pub fn appendJsonString(arena: std.mem.Allocator, output: *std.ArrayList(u8), text: []const u8) !void {
    try output.append(arena, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try output.appendSlice(arena, "\\\""),
            '\\' => try output.appendSlice(arena, "\\\\"),
            '\n' => try output.appendSlice(arena, "\\n"),
            '\r' => try output.appendSlice(arena, "\\r"),
            '\t' => try output.appendSlice(arena, "\\t"),
            else => {
                if (byte < 0x20) {
                    try output.print(arena, "\\u{x:0>4}", .{byte});
                } else {
                    try output.append(arena, byte);
                }
            },
        }
    }
    try output.append(arena, '"');
}

pub fn appendDiagnosticObject(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    path: []const u8,
    line: u32,
    message: []const u8,
) !void {
    try output.appendSlice(arena, "{\"path\":");
    try appendJsonString(arena, output, path);
    try output.print(arena, ",\"line\":{d},\"message\":", .{line});
    try appendJsonString(arena, output, message);
    try output.append(arena, '}');
}

pub fn appendDiagnostics(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    source: []const u8,
    view: *const tooling.QueryView,
    limit: usize,
    written: *usize,
) !void {
    for (view.warnings) |warning| {
        if (written.* >= limit) return;
        if (written.* > 0) try output.append(arena, ',');
        try output.appendSlice(arena, "{\"range\":");
        try appendLineRange(arena, output, source, warning.line);
        try output.appendSlice(arena, ",\"severity\":2,\"source\":\"crucible\",\"message\":");
        try appendJsonString(arena, output, warning.message);
        try output.append(arena, '}');
        written.* += 1;
    }
    if (view.diagnostic) |diagnostic| {
        if (written.* >= limit) return;
        if (written.* > 0) try output.append(arena, ',');
        try output.appendSlice(arena, "{\"range\":");
        try appendLineRange(arena, output, source, diagnostic.line);
        try output.appendSlice(arena, ",\"severity\":1,\"source\":\"crucible\",\"message\":");
        try appendJsonString(arena, output, diagnostic.message);
        try output.append(arena, '}');
        written.* += 1;
    }
}

fn appendLineRange(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    source: []const u8,
    diagnostic_line: u32,
) !void {
    const target_line: usize = if (diagnostic_line > 0) diagnostic_line - 1 else 0;
    var current_line: usize = 0;
    var line_start: usize = 0;
    var line_end: usize = source.len;
    var cursor: usize = 0;
    while (true) {
        const newline = std.mem.indexOfScalarPos(u8, source, cursor, '\n') orelse source.len;
        if (current_line == target_line) {
            line_start = cursor;
            line_end = newline;
            break;
        }
        if (newline == source.len) {
            line_start = source.len;
            line_end = source.len;
            break;
        }
        cursor = newline + 1;
        current_line += 1;
    }
    if (line_end > line_start and source[line_end - 1] == '\r') line_end -= 1;
    const end_character = utf16Length(source[line_start..line_end]);
    try output.print(
        arena,
        "{{\"start\":{{\"line\":{d},\"character\":0}},\"end\":{{\"line\":{d},\"character\":{d}}}}}",
        .{ target_line, target_line, end_character },
    );
}

pub fn encodeDiagnosticsNotification(
    arena: std.mem.Allocator,
    uri: []const u8,
    version: i64,
    source: []const u8,
    view: *const tooling.QueryView,
    max_diagnostics: usize,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.print(arena, ",\"version\":{d},\"diagnostics\":[", .{version});
    var written: usize = 0;
    try appendDiagnostics(arena, &output, source, view, max_diagnostics, &written);
    try output.appendSlice(arena, "]}}");
    return output.items;
}

pub fn encodeEmptyDiagnosticsNotification(arena: std.mem.Allocator, uri: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.appendSlice(arena, ",\"diagnostics\":[]}}");
    return output.items;
}

pub fn encodeDocumentErrorNotification(
    arena: std.mem.Allocator,
    uri: []const u8,
    version: i64,
    code: []const u8,
    message: []const u8,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try appendJsonString(arena, &output, uri);
    try output.print(arena, ",\"version\":{d},\"diagnostics\":[{{", .{version});
    try output.appendSlice(arena, "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"severity\":1,\"source\":\"crucible\",\"code\":");
    try appendJsonString(arena, &output, code);
    try output.appendSlice(arena, ",\"message\":");
    try appendJsonString(arena, &output, message);
    try output.appendSlice(arena, "}]}}");
    return output.items;
}

pub fn applyChanges(
    gpa: std.mem.Allocator,
    max_document_bytes: usize,
    source: []const u8,
    changes: []const std.json.Value,
    cancel: ?cancel_mod.Cancellation,
) !std.ArrayList(u8) {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(gpa);
    try buffer.appendSlice(gpa, source);
    for (changes) |change_value| {
        if (cancel) |token| try token.check();
        if (change_value != .object) return error.InvalidParams;
        const change = change_value.object;
        const text_value = change.get("text") orelse return error.InvalidParams;
        const text = switch (text_value) {
            .string => |value| value,
            else => return error.InvalidParams,
        };
        if (change.get("range")) |range_value| {
            if (range_value != .object) return error.InvalidParams;
            const start_value = range_value.object.get("start") orelse return error.InvalidParams;
            const end_value = range_value.object.get("end") orelse return error.InvalidParams;
            const start = try parsePosition(start_value);
            const end = try parsePosition(end_value);
            const start_offset = positionToOffset(buffer.items, start.line, start.character) orelse
                return error.InvalidParams;
            const end_offset = positionToOffset(buffer.items, end.line, end.character) orelse
                return error.InvalidParams;
            if (start_offset > end_offset) return error.InvalidParams;
            const next_len = buffer.items.len - (end_offset - start_offset) + text.len;
            if (next_len > max_document_bytes) return error.SourceTooLarge;
            try buffer.replaceRange(gpa, start_offset, end_offset - start_offset, text);
        } else {
            if (text.len > max_document_bytes) return error.SourceTooLarge;
            buffer.clearRetainingCapacity();
            try buffer.appendSlice(gpa, text);
        }
    }
    return buffer;
}

fn parsePosition(value: std.json.Value) !Position {
    if (value != .object) return error.InvalidParams;
    const line_value = value.object.get("line") orelse return error.InvalidParams;
    const character_value = value.object.get("character") orelse return error.InvalidParams;
    if (line_value != .integer or character_value != .integer) return error.InvalidParams;
    if (line_value.integer < 0 or character_value.integer < 0) return error.InvalidParams;
    return .{
        .line = @intCast(line_value.integer),
        .character = @intCast(character_value.integer),
    };
}

fn positionToOffset(source: []const u8, target_line: usize, target_character: usize) ?usize {
    var current_line: usize = 0;
    var line_start: usize = 0;
    var cursor: usize = 0;
    while (true) {
        const newline = std.mem.indexOfScalarPos(u8, source, cursor, '\n');
        const line_end = newline orelse source.len;
        const content_end = if (line_end > line_start and source[line_end - 1] == '\r') line_end - 1 else line_end;
        if (current_line == target_line) {
            var units: usize = 0;
            var index = line_start;
            while (index < content_end) {
                if (units == target_character) return index;
                const step = utf8Step(source, index) orelse return null;
                if (index + step.len > content_end) return null;
                if (units + step.units > target_character) return null;
                units += step.units;
                index += step.len;
            }
            if (units == target_character) return content_end;
            return null;
        }
        if (newline == null) return null;
        cursor = line_end + 1;
        line_start = cursor;
        current_line += 1;
    }
}

fn utf8Step(bytes: []const u8, index: usize) ?Utf8Step {
    if (index >= bytes.len) return null;
    const first = bytes[index];
    if (first < 0x80) return .{ .len = 1, .units = 1 };
    if ((first & 0xE0) == 0xC0) {
        if (index + 1 >= bytes.len or bytes[index + 1] & 0xC0 != 0x80) return null;
        return .{ .len = 2, .units = 1 };
    }
    if ((first & 0xF0) == 0xE0) {
        if (index + 2 >= bytes.len or bytes[index + 1] & 0xC0 != 0x80 or bytes[index + 2] & 0xC0 != 0x80) return null;
        return .{ .len = 3, .units = 1 };
    }
    if ((first & 0xF8) == 0xF0) {
        if (index + 3 >= bytes.len or bytes[index + 1] & 0xC0 != 0x80 or bytes[index + 2] & 0xC0 != 0x80 or bytes[index + 3] & 0xC0 != 0x80) return null;
        return .{ .len = 4, .units = 2 };
    }
    return null;
}

fn utf16Length(bytes: []const u8) usize {
    var units: usize = 0;
    var index: usize = 0;
    while (index < bytes.len) {
        const step = utf8Step(bytes, index) orelse {
            index += 1;
            units += 1;
            continue;
        };
        if (index + step.len > bytes.len) {
            index += 1;
            units += 1;
            continue;
        }
        units += step.units;
        index += step.len;
    }
    return units;
}
