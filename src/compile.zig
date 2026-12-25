const std = @import("std");
const c = @import("ingot");
const Preprocessor = @import("pp/preprocessor.zig").Preprocessor;
const Options = @import("pp/preprocessor.zig").Options;
const Token = @import("pp/token.zig").Token;
const Parser = @import("parse/parser.zig").Parser;
const context = @import("lower/context.zig");
const module = @import("lower/module.zig");
const types = @import("sema/types.zig");

pub const Diagnostic = struct {
    line: u32 = 0,
    message: []const u8 = "",
};

pub const Result = union(enum) {
    // NOTE: an ELF object, allocated in the arena.
    object: []const u8,
    failed: Diagnostic,
};

// NOTE: `arena` holds everything about the translation unit and may be freed once the result is used.
pub fn compile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    optimization: u8,
) !Result {
    var pp = try Preprocessor.init(gpa, arena, io, preprocessor_options);
    defer pp.deinit();
    var tokens: std.ArrayList(Token) = .empty;
    pp.start(path, source) catch return .{ .failed = .{ .message = "cannot read the source" } };
    while (true) {
        const token = pp.next() catch return .{ .failed = .{ .line = pp.diagnostic.line, .message = pp.diagnostic.message } };
        if (token.kind == .end) break;
        try tokens.append(arena, token);
    }
    for (pp.pragmas.items) |pragma| {
        if (pragma.tokens.len > 0 and std.mem.eql(u8, pragma.tokens[0].text, "pack")) {
            return .{ .failed = .{ .line = pragma.tokens[0].line, .message = "#pragma pack is not supported yet" } };
        }
    }
    var parser = try Parser.init(gpa, arena, &pp.identifiers, tokens.items);
    const tree = parser.parse() catch return .{ .failed = .{ .line = parser.diagnostic.line, .message = parser.diagnostic.message } };

    const ig = c.ig_context_new() orelse return error.OutOfMemory;
    defer c.ig_context_free(ig);
    var lowering = context.Context{
        .arena = arena,
        .tree = &tree,
        .tokens = tokens.items,
        .names = &pp.identifiers,
        .context = ig,
        .module = c.ig_module_new(ig, "crucible") orelse return error.OutOfMemory,
        .types = try types.Table.init(arena),
    };
    try defineVaList(&lowering);
    module.translationUnit(&lowering) catch |err| switch (err) {
        error.CompileFailed => return .{ .failed = .{ .line = lowering.diagnostic.line, .message = lowering.diagnostic.message } },
        else => return err,
    };

    if (c.ig_module_verify(lowering.module) != c.IG_OK) {
        return .{ .failed = .{ .message = "internal error: the lowered module does not verify" } };
    }
    const target = c.ig_target_host(ig) orelse return .{ .failed = .{ .message = "unsupported host" } };
    var options = std.mem.zeroes(c.ig_options);
    options.opt_level = optimization;
    var data: [*c]u8 = null;
    var size: usize = 0;
    if (c.ig_compile_object_mem(lowering.module, target, &options, &data, &size) != c.IG_OK) {
        return .{ .failed = .{ .message = "internal error: code generation failed" } };
    }
    defer c.ig_free(data);
    return .{ .object = try arena.dupe(u8, data[0..size]) };
}

// NOTE: the x86-64 `va_list`, an array of one record so that it is passed by address.
fn defineVaList(ctx: *context.Context) !void {
    const layout = try ctx.arena.create(types.Record);
    layout.* = .{ .is_union = false, .complete = true, .size = 24, .alignment = 8 };
    const element = try ctx.types.add(ctx.arena, .{ .kind = .record, .record = layout });
    ctx.va_list = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = 1 });
}
