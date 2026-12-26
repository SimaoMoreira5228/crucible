const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const record = @import("record.zig");
const builtin = @import("builtin.zig");
const library = @import("library.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: a function's address is that of an external global with its name.
pub fn address(ctx: *Context, node: u32, symbol: context.Symbol) Error!Value {
    try ctx.referenced.put(ctx.arena, ctx.token(node).id, {});
    const byte = try ctx.irType(node, types.char_type);
    const global = try ctx.check(node, c.ig_global_new(ctx.module, symbol.storage.function.ptr, byte, 1));
    if (ctx.weak.contains(ctx.token(node).id)) {
        try ctx.succeed(node, c.ig_global_set_linkage(global, c.IG_LINKAGE_WEAK));
    }
    const value = try ctx.check(node, c.ig_global_addr(ctx.function.?.builder, global));
    return .{ .type = try ctx.types.pointer(ctx.arena, symbol.type), .value = value };
}

// NOTE: C89 lets a function be called before anything declares it, as one that returns `int`.
fn declareImplicitly(ctx: *Context, node: u32, id: Id) Error!context.Symbol {
    const kind = try ctx.types.add(ctx.arena, .{ .kind = .function, .child = types.int_type, .unprototyped = true });
    const symbol = context.Symbol{ .type = kind, .storage = .{ .function = try ctx.linkName(id, try ctx.note(node)) } };
    try ctx.declare(id, symbol);
    return symbol;
}

pub fn lower(ctx: *Context, node: u32) Error!Value {
    const parts = try ctx.children(node);
    const callee = parts[0];
    var direct: ?[:0]const u8 = null;
    var indirect: ?*c.ig_value = null;
    var signature: types.Id = undefined;

    var symbol = if (ctx.tag(callee) == .identifier) ctx.symbols.get(ctx.token(callee).id) else null;
    if (symbol == null and ctx.tag(callee) == .identifier) {
        const name = ctx.token(callee).text;
        if (try builtin.call(ctx, node, name, parts[1..])) |result| return result;
        if (library.find(name)) |found| return library.call(ctx, node, found, parts[1..]);
        symbol = try declareImplicitly(ctx, node, ctx.token(callee).id);
    }
    if (symbol != null and symbol.?.storage == .function) {
        direct = symbol.?.storage.function;
        try ctx.referenced.put(ctx.arena, ctx.token(callee).id, {});
        signature = symbol.?.type;
    } else {
        const pointer = try expression.rvalue(ctx, callee);
        const found = ctx.types.get(pointer.type);
        if (found.kind != .pointer or ctx.types.get(found.child).kind != .function) {
            return ctx.fail(node, "only a function can be called");
        }
        indirect = pointer.value;
        signature = found.child;
    }

    const found = ctx.types.get(signature);
    const count = parts.len - 1;
    if (!found.unprototyped and (count < found.parameters.len or (!found.variadic and count > found.parameters.len))) {
        return ctx.fail(node, "wrong number of arguments");
    }
    const arguments = try ctx.arena.alloc(?*c.ig_value, count);
    const extra = try ctx.arena.alloc(?types.Id, count);
    @memset(extra, null);
    for (parts[1..], arguments, 0..) |part, *argument, index| {
        var value = try expression.rvalue(ctx, part);
        if (index >= found.parameters.len and ctx.isRecord(value.type)) extra[index] = value.type;
        if (index < found.parameters.len) {
            value = try expression.convert(ctx, part, value, found.parameters[index]);
        } else if (ctx.types.isInteger(value.type)) {
            var promoted = ctx.types.promote(value.type);
            const bits = ctx.types.get(promoted).bits;
            if (bits > 32 and bits < 64) promoted = types.long_type;
            value = try expression.convert(ctx, part, value, promoted);
        } else if (value.type == types.float_type) {
            value = try expression.convert(ctx, part, value, types.double_type);
        }
        argument.* = value.value orelse return ctx.fail(part, "a void value is passed");
    }

    const builder = ctx.function.?.builder;
    if (ctx.check_null) {
        if (indirect) |pointer| {
            _ = try ctx.check(node, c.ig_check_null(builder, pointer, context.trap_null));
        }
    }
    const result = try ctx.irType(node, found.child);
    const emitted = if (direct) |name|
        c.ig_call_symbol(builder, name.ptr, result, arguments.ptr, count, c.IG_CC_C)
    else
        c.ig_call_indirect(builder, indirect, arguments.ptr, count, result, c.IG_CC_C);
    const value = try ctx.check(node, emitted);
    if (found.variadic or found.unprototyped) {
        const named: u32 = @intCast(if (found.unprototyped) count else found.parameters.len);
        try ctx.succeed(node, c.ig_call_set_variadic(builder, value, named));
    }
    for (0..count) |index| {
        const kind = if (index < found.parameters.len) found.parameters[index] else extra[index] orelse continue;
        if (!ctx.isRecord(kind)) continue;
        const layout = try record.layout(ctx, node, kind);
        try ctx.succeed(node, c.ig_call_set_arg_struct(builder, value, @intCast(index), layout));
    }
    if (ctx.isRecord(found.child)) {
        try ctx.succeed(node, c.ig_call_set_result_struct(builder, value, try record.layout(ctx, node, found.child)));
    }
    if (found.child == types.void_type) return .{ .type = types.void_type };
    return .{ .type = found.child, .value = value };
}
