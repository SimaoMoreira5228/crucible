const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

fn list(ctx: *Context, node: u32) Error!*c.ig_value {
    const value = try expression.rvalue(ctx, node);
    if (ctx.types.get(value.type).kind != .pointer) return ctx.fail(node, "not a va_list");
    return value.value.?;
}

fn swapBytes(ctx: *Context, node: u32, argument: u32, kind: types.Id) Error!Value {
    const b = ctx.function.?.builder;
    const value = try expression.convert(ctx, node, try expression.rvalue(ctx, argument), kind);
    const ty = try ctx.irType(node, kind);
    const bytes: u64 = ctx.types.size(kind).?;
    var result = try ctx.check(node, c.ig_const_int(b, ty, 0));
    for (0..bytes) |index| {
        const from = try ctx.check(node, c.ig_const_int(b, ty, @intCast(index * 8)));
        const to = try ctx.check(node, c.ig_const_int(b, ty, @intCast((bytes - 1 - index) * 8)));
        const mask = try ctx.check(node, c.ig_const_int(b, ty, 0xff));
        var byte = try ctx.check(node, c.ig_lshr(b, value.value, from, 0));
        byte = try ctx.check(node, c.ig_and(b, byte, mask, 0));
        result = try ctx.check(node, c.ig_or(b, result, try ctx.check(node, c.ig_shl(b, byte, to, 0)), 0));
    }
    return .{ .type = kind, .value = result };
}

fn floatingConstant(ctx: *Context, node: u32, kind: types.Id, value: f64) Error!Value {
    const ty = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_const_float(ctx.function.?.builder, ty, value)) };
}

// NOTE: null when the name is not a builtin that is handled here.
pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    if (!std.mem.startsWith(u8, name, "__builtin_")) return null;
    const rest = name["__builtin_".len..];
    const eql = std.mem.eql;
    const b = ctx.function.?.builder;
    const none = Value{ .type = types.void_type };

    if (eql(u8, rest, "unreachable") or eql(u8, rest, "trap")) {
        try ctx.succeed(node, c.ig_builder_unreachable(b));
        ctx.function.?.terminated = true;
        return none;
    }
    if (eql(u8, rest, "inf") or eql(u8, rest, "huge_val")) return try floatingConstant(ctx, node, types.double_type, std.math.inf(f64));
    if (eql(u8, rest, "inff") or eql(u8, rest, "huge_valf")) return try floatingConstant(ctx, node, types.float_type, std.math.inf(f64));
    if (eql(u8, rest, "nan")) return try floatingConstant(ctx, node, types.double_type, std.math.nan(f64));
    if (eql(u8, rest, "nanf")) return try floatingConstant(ctx, node, types.float_type, std.math.nan(f64));

    if (arguments.len == 0) return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
    if (eql(u8, rest, "va_start") or eql(u8, rest, "c23_va_start")) {
        try ctx.succeed(node, c.ig_va_start(b, try list(ctx, arguments[0])));
        return none;
    }
    if (eql(u8, rest, "va_end")) return none;
    if (eql(u8, rest, "va_copy") and arguments.len == 2) {
        const size = ctx.types.size(ctx.va_list).?;
        try expression.memory(ctx, node, "memcpy", try list(ctx, arguments[0]), try list(ctx, arguments[1]), size);
        return none;
    }
    if (eql(u8, rest, "expect")) {
        return try expression.convert(ctx, node, try expression.rvalue(ctx, arguments[0]), types.long_type);
    }
    if (eql(u8, rest, "constant_p")) {
        const folded = if (constant.evaluate(ctx, arguments[0])) |_| true else |err| switch (err) {
            error.CompileFailed => false,
            else => return err,
        };
        return try expression.integer(ctx, node, types.int_type, @intFromBool(folded));
    }
    if (eql(u8, rest, "bswap16")) return try swapBytes(ctx, node, arguments[0], types.unsigned_short);
    if (eql(u8, rest, "bswap32")) return try swapBytes(ctx, node, arguments[0], types.unsigned_int);
    if (eql(u8, rest, "bswap64")) return try swapBytes(ctx, node, arguments[0], types.unsigned_long);
    return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
}
