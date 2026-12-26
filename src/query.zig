const std = @import("std");
const Preprocessor = @import("pp/preprocessor.zig").Preprocessor;
const Options = @import("pp/preprocessor.zig").Options;
const Token = @import("pp/token.zig").Token;
const Parser = @import("parse/parser.zig").Parser;
const ast = @import("parse/ast.zig");
const support = @import("support.zig");
const compile = @import("compile.zig");
const cancel_mod = @import("cancel.zig");

pub const Kind = enum(u8) {
    tokens,
    ast,
};

pub const Diagnostic = compile.Diagnostic;
pub const Settings = compile.Settings;

pub const QueryResult = union(enum) {
    data: []const u8,
    failed: Diagnostic,
};

const max_query_bytes = 64 * 1024 * 1024;

pub fn query(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings: Settings,
    kind: Kind,
) !QueryResult {
    if (settings.cancel) |cancel| try cancel.check();
    var supported = preprocessor_options;
    supported.attributes = &support.attributes;
    supported.builtins = &support.builtins;
    supported.cancel = settings.cancel;
    var pp = try Preprocessor.init(gpa, arena, io, supported);
    defer pp.deinit();
    var tokens: std.ArrayList(Token) = .empty;
    pp.start(path, source) catch return .{ .failed = try diagnostic(arena, "", 0, "cannot read the source") };
    while (true) {
        const token = pp.next() catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => {
                try copyWarnings(arena, settings.warnings, pp.warnings.items);
                try copyProbes(arena, settings.probes, pp.probes.items);
                try copyIncludes(arena, &pp, settings.includes);
                return .{ .failed = try diagnostic(
                    arena,
                    pp.diagnostic.path,
                    pp.diagnostic.line,
                    pp.diagnostic.message,
                ) };
            },
        };
        if (token.kind == .end) break;
        try tokens.append(arena, token);
    }
    if (settings.cancel) |cancel| try cancel.check();
    try copyWarnings(arena, settings.warnings, pp.warnings.items);
    try copyProbes(arena, settings.probes, pp.probes.items);
    try copyIncludes(arena, &pp, settings.includes);

    return switch (kind) {
        .tokens => try writeTokens(arena, &pp, tokens.items, settings.cancel),
        .ast => blk: {
            var parser = try Parser.init(gpa, arena, &pp.identifiers, tokens.items);
            parser.cancel = settings.cancel;
            const tree = parser.parse() catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                else => {
                    const file_name = if (parser.diagnostic.file < pp.file_names.items.len)
                        pp.file_names.items[parser.diagnostic.file]
                    else
                        "";
                    break :blk .{ .failed = try diagnostic(
                        arena,
                        file_name,
                        parser.diagnostic.line,
                        parser.diagnostic.message,
                    ) };
                },
            };
            if (settings.cancel) |cancel| try cancel.check();
            break :blk writeAst(arena, &pp, tokens.items, &tree, settings.cancel);
        },
    };
}

fn writeTokens(
    arena: std.mem.Allocator,
    pp: *Preprocessor,
    tokens: []const Token,
    cancel: ?cancel_mod.Cancellation,
) !QueryResult {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"schema\":1,\"kind\":\"tokens\",\"tokens\":[");
    for (tokens, 0..) |token, index| {
        if (cancel) |value| try value.check();
        if (index > 0) try text.append(arena, ',');
        try text.appendSlice(arena, "{\"kind\":");
        try appendJsonString(arena, &text, @tagName(token.kind));
        try text.appendSlice(arena, ",\"punctuator\":");
        try appendJsonString(arena, &text, @tagName(token.punctuator));
        try text.appendSlice(arena, ",\"text\":");
        try appendJsonString(arena, &text, token.text);
        try text.appendSlice(arena, ",\"file\":");
        const file = if (token.file < pp.file_names.items.len) pp.file_names.items[token.file] else "";
        try appendJsonString(arena, &text, file);
        try text.print(arena, ",\"line\":{d}}}", .{token.line});
        if (text.items.len > max_query_bytes) return .{ .failed = try diagnostic(arena, "", 0, "query result too large") };
    }
    try text.appendSlice(arena, "]}");
    return .{ .data = text.items };
}

fn writeAst(
    arena: std.mem.Allocator,
    pp: *const Preprocessor,
    tokens: []const Token,
    tree: *const ast.Ast,
    cancel: ?cancel_mod.Cancellation,
) !QueryResult {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"schema\":1,\"kind\":\"ast\",\"ast\":");
    writeNode(arena, &text, pp, tokens, tree, tree.root(), 0, cancel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QueryTooLarge => return .{ .failed = try diagnostic(arena, "", 0, "query result too large") },
        error.Cancelled => return error.Cancelled,
    };
    try text.append(arena, '}');
    return .{ .data = text.items };
}

fn writeNode(
    arena: std.mem.Allocator,
    text: *std.ArrayList(u8),
    pp: *const Preprocessor,
    tokens: []const Token,
    tree: *const ast.Ast,
    node: u32,
    depth: usize,
    cancel: ?cancel_mod.Cancellation,
) error{ OutOfMemory, QueryTooLarge, Cancelled }!void {
    if (cancel) |value| try value.check();
    if (depth > 4096) return error.QueryTooLarge;
    if (text.items.len > max_query_bytes) return error.QueryTooLarge;
    const tag = tree.nodes.items(.tag)[node];
    const token_index = tree.nodes.items(.token)[node];
    const token: Token = if (token_index < tokens.len) tokens[token_index] else .{ .kind = .end };
    try text.appendSlice(arena, "{\"tag\":");
    try appendJsonString(arena, text, @tagName(tag));
    try text.appendSlice(arena, ",\"text\":");
    try appendJsonString(arena, text, token.text);
    try text.appendSlice(arena, ",\"file\":");
    const file = if (token.file < pp.file_names.items.len) pp.file_names.items[token.file] else "";
    try appendJsonString(arena, text, file);
    try text.print(arena, ",\"line\":{d},\"children\":[", .{token.line});
    var children = tree.children(node);
    var first = true;
    while (children.next()) |child| {
        if (!first) try text.append(arena, ',');
        first = false;
        try writeNode(arena, text, pp, tokens, tree, child, depth + 1, cancel);
    }
    try text.appendSlice(arena, "]}");
}

fn appendJsonString(arena: std.mem.Allocator, list: *std.ArrayList(u8), value: []const u8) error{OutOfMemory}!void {
    try list.append(arena, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try list.appendSlice(arena, "\\\""),
            '\\' => try list.appendSlice(arena, "\\\\"),
            '\n' => try list.appendSlice(arena, "\\n"),
            '\r' => try list.appendSlice(arena, "\\r"),
            '\t' => try list.appendSlice(arena, "\\t"),
            else => {
                if (byte < 0x20 or byte >= 0x80) {
                    try list.print(arena, "\\u00{x:0>2}", .{byte});
                } else {
                    try list.append(arena, byte);
                }
            },
        }
    }
    try list.append(arena, '"');
}

fn copyProbes(
    arena: std.mem.Allocator,
    output: ?*std.ArrayList(compile.IncludeProbe),
    probes: []const compile.IncludeProbe,
) !void {
    const list = output orelse return;
    for (probes) |probe| {
        try list.append(arena, .{
            .name = try arena.dupe(u8, probe.name),
            .angled = probe.angled,
            .next = probe.next,
            .found = probe.found,
            .from_path = try arena.dupe(u8, probe.from_path),
            .from_directory = probe.from_directory,
            .resolved_path = if (probe.resolved_path) |resolved| try arena.dupe(u8, resolved) else null,
        });
    }
}

fn copyIncludes(
    arena: std.mem.Allocator,
    pp: *const Preprocessor,
    output: ?*std.ArrayList([]const u8),
) !void {
    const includes = output orelse return;
    var paths = pp.loaded.keyIterator();
    while (paths.next()) |found| {
        const owned = try arena.dupe(u8, found.*);
        try includes.append(arena, owned);
    }
    for (pp.embedded.items) |found| {
        const owned = try arena.dupe(u8, found);
        try includes.append(arena, owned);
    }
}

fn copyWarnings(
    arena: std.mem.Allocator,
    output: ?*std.ArrayList(compile.Warning),
    warnings: []const compile.Warning,
) !void {
    const list = output orelse return;
    for (warnings) |warning| {
        try list.append(arena, .{
            .path = if (warning.path.len > 0) try arena.dupe(u8, warning.path) else "",
            .line = warning.line,
            .message = if (warning.message.len > 0) try arena.dupe(u8, warning.message) else "",
        });
    }
}

fn diagnostic(
    arena: std.mem.Allocator,
    path: []const u8,
    line: u32,
    message: []const u8,
) !Diagnostic {
    return .{
        .path = if (path.len > 0) try arena.dupe(u8, path) else "",
        .line = line,
        .message = if (message.len > 0) try arena.dupe(u8, message) else "",
    };
}
