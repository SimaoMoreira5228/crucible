const std = @import("std");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const calls = @import("call.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: the arguments are the candidate functions followed by the operands, as many as each takes.
pub fn call(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const first = try parameters(ctx, node, arguments, 0);
    if (first.len == 0 or arguments.len <= first.len) return ctx.fail(node, "too few arguments to __builtin_tgmath");
    const candidates = arguments[0 .. arguments.len - first.len];
    const operands = arguments[candidates.len..];

    // NOTE: a parameter is generic where the candidates disagree about it.
    const generic = try ctx.arena.alloc(bool, first.len);
    @memset(generic, false);
    for (1..candidates.len) |index| {
        const found = try parameters(ctx, node, arguments, index);
        if (found.len != first.len) return ctx.fail(node, "the functions of __builtin_tgmath differ in arity");
        for (generic, found, first) |*differs, mine, theirs| {
            if (!ctx.types.same(ctx.types.plain(mine), ctx.types.plain(theirs))) differs.* = true;
        }
    }

    var wanted: ?types.Id = null;
    for (generic, operands) |differs, operand| {
        if (!differs) continue;
        var kind = ctx.types.plain(try expression.typeOf(ctx, operand));
        if (ctx.types.isInteger(kind)) kind = types.double_type;
        wanted = if (wanted) |other| ctx.types.common(other, kind) else kind;
    }

    if (wanted == null) return calls.apply(ctx, node, candidates[0], operands);

    for (candidates, 0..) |candidate, index| {
        const found = try parameters(ctx, node, arguments, index);
        const matches = for (generic, found) |differs, parameter| {
            if (differs and !ctx.types.same(ctx.types.plain(parameter), wanted.?)) break false;
        } else true;
        if (matches) return calls.apply(ctx, node, candidate, operands);
    }
    return ctx.fail(node, "no function of __builtin_tgmath takes these types");
}

fn parameters(ctx: *Context, node: u32, arguments: []const u32, index: usize) Error![]const types.Id {
    const argument = arguments[index];
    if (ctx.tag(argument) == .identifier) {
        if (ctx.symbols.get(ctx.token(argument).id)) |symbol| {
            if (symbol.storage == .function) return ctx.types.get(symbol.type).parameters;
        }
    }
    return ctx.fail(node, "__builtin_tgmath expects functions before the operands");
}
