const std = @import("std");
const pack = @import("pp/pack.zig");
const print = @import("pp/print.zig");
const support = @import("support.zig");
const c = @import("ingot");
const Preprocessor = @import("pp/preprocessor.zig").Preprocessor;
const Options = @import("pp/preprocessor.zig").Options;
const Token = @import("pp/token.zig").Token;
const Parser = @import("parse/parser.zig").Parser;
const context = @import("lower/context.zig");
const module = @import("lower/module.zig");
const types = @import("sema/types.zig");

pub const Diagnostic = struct {
    // NOTE: empty when the problem is not at a place in a file.
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
};

pub const Warning = @import("pp/preprocessor.zig").Diagnostic;

pub const Emit = enum { object, ir, preprocessed };

pub const Settings = struct {
    optimization: u8 = 0,
    emit: Emit = .object,
    // NOTE: position independent code, as a shared library needs.
    pic: bool = false,
    // NOTE: line numbers for debuggers.
    debug: bool = false,
    // NOTE: given the path of every file included, in no particular order.
    includes: ?*std.ArrayList([]const u8) = null,
    // NOTE: diagnostics that did not stop compilation, in emission order.
    warnings: ?*std.ArrayList(Warning) = null,
};

pub const Result = union(enum) {
    // NOTE: an ELF object, the textual IR or the preprocessed source, allocated in the arena.
    object: []const u8,
    failed: Diagnostic,
};

fn copyWarnings(
    arena: std.mem.Allocator,
    output: ?*std.ArrayList(Warning),
    warnings: []const Warning,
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

// NOTE: `arena` holds everything about the translation unit and may be freed once the result is used.
pub fn compile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings: Settings,
) !Result {
    var supported = preprocessor_options;
    supported.attributes = &support.attributes;
    supported.builtins = &support.builtins;
    var pp = try Preprocessor.init(gpa, arena, io, supported);
    defer pp.deinit();
    var tokens: std.ArrayList(Token) = .empty;
    const at = struct {
        fn place(p: *const Preprocessor, file: u16, line: u32, message: []const u8) Result {
            const name = if (file < p.file_names.items.len) p.file_names.items[file] else "";
            return .{ .failed = .{ .path = name, .line = line, .message = message } };
        }
    }.place;
    pp.start(path, source) catch return .{ .failed = .{ .message = "cannot read the source" } };
    while (true) {
        const token = pp.next() catch {
            try copyWarnings(arena, settings.warnings, pp.warnings.items);
            return .{ .failed = .{ .path = pp.diagnostic.path, .line = pp.diagnostic.line, .message = pp.diagnostic.message } };
        };
        if (token.kind == .end) break;
        try tokens.append(arena, token);
    }
    try copyWarnings(arena, settings.warnings, pp.warnings.items);
    if (settings.includes) |includes| {
        var paths = pp.loaded.keyIterator();
        while (paths.next()) |found| {
            try includes.append(arena, found.*);
        }
        try includes.appendSlice(arena, pp.embedded.items);
    }
    if (settings.emit == .preprocessed) {
        var text: std.Io.Writer.Allocating = .init(arena);
        try print.write(&text.writer, &pp, tokens.items);
        return .{ .object = text.written() };
    }
    var packing: std.ArrayList(pack.Change) = .empty;
    if (try pack.changes(arena, &pp, &packing)) |bad| return at(&pp, bad.file, bad.line, "unsupported #pragma pack");
    var parser = try Parser.init(gpa, arena, &pp.identifiers, tokens.items);
    const tree = parser.parse() catch return at(&pp, parser.diagnostic.file, parser.diagnostic.line, parser.diagnostic.message);

    const ig = c.ig_context_new() orelse return error.OutOfMemory;
    defer c.ig_context_free(ig);
    var lowering = context.Context{
        .arena = arena,
        .tree = &tree,
        .tokens = tokens.items,
        .packing = packing.items,
        .names = &pp.identifiers,
        .context = ig,
        .module = c.ig_module_new(ig, "crucible") orelse return error.OutOfMemory,
        .types = try types.Table.init(arena),
    };
    if (settings.debug) lowering.debug_files = try addFiles(arena, lowering.module, path, pp.file_names.items);
    try defineVaList(&lowering);
    module.translationUnit(&lowering) catch |err| switch (err) {
        error.CompileFailed => return at(&pp, lowering.diagnostic.file, lowering.diagnostic.line, lowering.diagnostic.message),
        else => return err,
    };

    var data: [*c]u8 = null;
    var size: usize = 0;
    if (settings.emit == .ir) {
        if (c.ig_module_print(lowering.module, &data, &size) != c.IG_OK) return error.OutOfMemory;
        defer c.ig_free(data);
        return .{ .object = try arena.dupe(u8, data[0..size]) };
    }
    const verified = c.ig_module_verify(lowering.module);
    if (verified != c.IG_OK) return internal(arena, "the lowered module does not verify", verified);
    const target = c.ig_target_host(ig) orelse return .{ .failed = .{ .message = "unsupported host" } };
    var options = std.mem.zeroes(c.ig_options);
    options.opt_level = settings.optimization;
    options.pic = @intFromBool(settings.pic);
    options.debug_info = @intFromBool(settings.debug);
    const generated = c.ig_compile_object_mem(lowering.module, target, &options, &data, &size);
    if (generated != c.IG_OK) return internal(arena, "code generation failed", generated);
    defer c.ig_free(data);
    return .{ .object = try arena.dupe(u8, data[0..size]) };
}

// NOTE: the file being compiled goes first, as debuggers name the unit after it.
fn addFiles(arena: std.mem.Allocator, target: *c.ig_module, path: []const u8, names: []const []const u8) ![]const u32 {
    var main: u32 = 0;
    if (c.ig_module_add_file(target, try arena.dupeSentinel(u8, path, 0), &main) != c.IG_OK) return error.OutOfMemory;
    const numbers = try arena.alloc(u32, names.len);
    for (names, numbers) |name, *number| {
        if (c.ig_module_add_file(target, try arena.dupeSentinel(u8, name, 0), number) != c.IG_OK) return error.OutOfMemory;
    }
    return numbers;
}

fn internal(arena: std.mem.Allocator, what: []const u8, status: c.ig_status) !Result {
    const reason = std.mem.span(c.ig_status_string(status));
    const message = try std.fmt.allocPrint(arena, "internal error: {s}: {s}", .{ what, reason });
    return .{ .failed = .{ .message = message } };
}

// NOTE: the x86-64 `va_list`, an array of one record so that it is passed by address.
fn defineVaList(ctx: *context.Context) !void {
    const layout = try ctx.arena.create(types.Record);
    layout.* = .{ .is_union = false, .complete = true, .size = 24, .alignment = 8 };
    const element = try ctx.types.add(ctx.arena, .{ .kind = .record, .record = layout });
    ctx.va_list = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = 1 });
}
