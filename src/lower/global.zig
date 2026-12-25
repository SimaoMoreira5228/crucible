const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
const constant = @import("constant.zig");
const literal = @import("literal.zig");
const call = @import("call.zig");

const Context = context.Context;
const Error = context.Error;
const Id = @import("../lex/identifiers.zig").Id;

pub fn completeArray(ctx: *Context, initial: u32, kind: types.Id) Error!types.Id {
    const found = ctx.types.get(kind);
    if (found.kind != .array or found.count != null) return kind;
    const count: u64 = switch (ctx.tag(initial)) {
        .string => (try literal.string(ctx, initial)).len,
        .initializer_list => (try ctx.children(initial)).len,
        else => return ctx.fail(initial, "unsupported array initializer"),
    };
    return ctx.types.add(ctx.arena, .{ .kind = .array, .child = found.child, .count = count });
}

fn encode(ctx: *Context, node: u32, kind: types.Id, bytes: []u8) Error!void {
    const found = ctx.types.get(kind);
    if (found.kind == .array) {
        if (ctx.tag(node) == .string and ctx.types.get(found.child).bits == 8) {
            const text = try literal.string(ctx, node);
            const length = @min(text.len, bytes.len);
            @memcpy(bytes[0..length], text[0..length]);
            return;
        }
        if (ctx.tag(node) != .initializer_list) return ctx.fail(node, "unsupported array initializer");
        const stride: usize = @intCast(ctx.types.size(found.child).?);
        for (try ctx.children(node), 0..) |item, index| {
            if (ctx.tag(item) == .designation) return ctx.fail(item, "designated initializers are not supported yet");
            if (index >= found.count.?) return ctx.fail(item, "too many initializers");
            try encode(ctx, item, found.child, bytes[index * stride ..][0..stride]);
        }
        return;
    }
    var value = node;
    if (ctx.tag(node) == .initializer_list) value = (try ctx.children(node))[0];
    const result = constant.fit(ctx, kind, (try constant.evaluate(ctx, value)).value);
    for (bytes, 0..) |*byte, index| {
        byte.* = @truncate(@as(u64, @bitCast(result)) >> @intCast(index * 8));
    }
}

pub fn declare(
    ctx: *Context,
    node: u32,
    id: Id,
    declared: types.Id,
    specified: declaration.Specified,
    initial: ?u32,
) Error!void {
    var kind = declared;
    if (initial) |found| kind = try completeArray(ctx, found, kind);
    // NOTE: a second declaration of the same file scope name defines or repeats the first.
    const previous = if (ctx.function == null) ctx.symbols.get(id) else null;
    const external = specified.external and initial == null;
    if (previous != null and initial == null) return;

    var name = try call.symbolName(ctx, id);
    if (ctx.function != null and !external) {
        name = try std.fmt.allocPrintSentinel(ctx.arena, "{s}.{d}", .{ name, ctx.strings }, 0);
        ctx.strings += 1;
    }
    const size = ctx.types.size(kind) orelse if (external) 1 else return ctx.fail(node, "a variable of incomplete type");

    var handle: *c.ig_global = undefined;
    if (previous != null and previous.?.storage == .global) {
        handle = previous.?.storage.global;
    } else {
        const byte = try ctx.irType(node, types.char_type);
        const ty = try ctx.check(node, c.ig_type_vector(ctx.context, @intCast(@max(size, 1)), byte, 0));
        handle = try ctx.check(node, c.ig_global_new(ctx.module, name.ptr, ty, @intFromBool(external)));
        try ctx.succeed(node, c.ig_global_set_alignment(handle, ctx.types.alignment(kind)));
        if (specified.static) try ctx.succeed(node, c.ig_global_set_linkage(handle, c.IG_LINKAGE_LOCAL));
    }
    if (!external) {
        const bytes = try ctx.arena.alloc(u8, @intCast(@max(size, 1)));
        @memset(bytes, 0);
        if (initial) |found| try encode(ctx, found, kind, bytes[0..@intCast(size)]);
        try ctx.succeed(node, c.ig_global_set_initializer(handle, bytes.ptr, bytes.len));
    }
    try ctx.declare(id, .{ .type = kind, .storage = .{ .global = handle } });
}
