const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const x86_builtin = @import("x86_builtin.zig");
const vector = @import("vector.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: the operations of SSE3 and SSE4.1 that are built from loads, shuffles and plain arithmetic.
pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const eql = std.mem.eql;
    const single = types.float_type;
    const double = types.double_type;
    if (eql(u8, name, "lddqu")) return try load(ctx, node, types.char_type, 1, arguments);
    if (eql(u8, name, "movntdqa")) return try load(ctx, node, types.long_long, 0, arguments);
    if (eql(u8, name, "movsldup")) return try duplicate(ctx, node, &.{ 0, 0, 2, 2 }, arguments);
    if (eql(u8, name, "movshdup")) return try duplicate(ctx, node, &.{ 1, 1, 3, 3 }, arguments);
    if (eql(u8, name, "addsubps")) return try addSubtract(ctx, node, single, &.{ 0, 5, 2, 7 }, arguments);
    if (eql(u8, name, "addsubpd")) return try addSubtract(ctx, node, double, &.{ 0, 3 }, arguments);
    if (eql(u8, name, "roundss")) return try roundLowest(ctx, node, single, &.{ 4, 1, 2, 3 }, arguments);
    if (eql(u8, name, "roundsd")) return try roundLowest(ctx, node, double, &.{ 2, 1 }, arguments);
    if (eql(u8, name, "insertps128")) return try insert(ctx, node, arguments);
    return null;
}

fn shuffle(ctx: *Context, node: u32, a: *c.ig_value, b: *c.ig_value, kind: types.Id, mask: []const u32) Error!Value {
    const ty = try ctx.irType(node, kind);
    const made = c.ig_shuffle(ctx.function.?.builder, a, b, ty, mask.ptr, @intCast(mask.len));
    return .{ .type = kind, .value = try ctx.check(node, made) };
}

fn load(ctx: *Context, node: u32, element: types.Id, alignment: u32, arguments: []const u32) Error!Value {
    if (arguments.len != 1) return ctx.fail(node, "wrong number of arguments");
    const address = (try expression.rvalue(ctx, arguments[0])).value orelse return ctx.fail(node, "an address is needed");
    const kind = try x86_builtin.shape(ctx, node, element, 16);
    const made = c.ig_load(ctx.function.?.builder, try ctx.irType(node, kind), address, alignment, 0);
    return .{ .type = kind, .value = try ctx.check(node, made) };
}

fn duplicate(ctx: *Context, node: u32, mask: []const u32, arguments: []const u32) Error!Value {
    if (arguments.len != 1) return ctx.fail(node, "wrong number of arguments");
    const value = try x86_builtin.operand(ctx, node, arguments[0], types.float_type, 16);
    const kind = try x86_builtin.shape(ctx, node, types.float_type, 16);
    return shuffle(ctx, node, value, value, kind, mask);
}

// NOTE: even lanes are subtracted and odd ones added.
fn addSubtract(ctx: *Context, node: u32, element: types.Id, mask: []const u32, arguments: []const u32) Error!Value {
    if (arguments.len != 2) return ctx.fail(node, "wrong number of arguments");
    const a = try x86_builtin.operand(ctx, node, arguments[0], element, 16);
    const b = try x86_builtin.operand(ctx, node, arguments[1], element, 16);
    const builder = ctx.function.?.builder;
    const difference = try ctx.check(node, c.ig_fsub(builder, a, b, 0));
    const sum = try ctx.check(node, c.ig_fadd(builder, a, b, 0));
    return shuffle(ctx, node, difference, sum, try x86_builtin.shape(ctx, node, element, 16), mask);
}

// NOTE: rounds the lowest lane of the second vector and keeps the rest of the first.
fn roundLowest(ctx: *Context, node: u32, element: types.Id, mask: []const u32, arguments: []const u32) Error!Value {
    if (arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const a = try x86_builtin.operand(ctx, node, arguments[0], element, 16);
    const b = try x86_builtin.operand(ctx, node, arguments[1], element, 16);
    const mode = try x86_builtin.immediate(ctx, node, arguments[2]);
    const kind = try x86_builtin.shape(ctx, node, element, 16);
    const direction = if (mode & 4 != 0) 0 else mode & 3;
    const rounded = c.ig_vector_op(ctx.function.?.builder, c.IG_VECTOR_ROUND, direction, b, null, try ctx.irType(node, kind));
    return shuffle(ctx, node, a, try ctx.check(node, rounded), kind, mask);
}

// NOTE: the immediate names the source lane, the lane it lands in and the lanes cleared afterwards.
fn insert(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    if (arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const a = try x86_builtin.operand(ctx, node, arguments[0], types.float_type, 16);
    const b = try x86_builtin.operand(ctx, node, arguments[1], types.float_type, 16);
    const selector = try x86_builtin.immediate(ctx, node, arguments[2]);
    const kind = try x86_builtin.shape(ctx, node, types.float_type, 16);

    var mask = [_]u32{ 0, 1, 2, 3 };
    mask[selector >> 4 & 3] = 4 + (selector >> 6);
    const placed = try shuffle(ctx, node, a, b, kind, &mask);
    if (selector & 15 == 0) return placed;

    var cleared = [_]u32{ 0, 1, 2, 3 };
    for (&cleared, 0..) |*lane, index| {
        if (selector >> @intCast(index) & 1 != 0) lane.* = @intCast(4 + index);
    }
    const nothing = try vector.zero(ctx, node, kind);
    return shuffle(ctx, node, placed.value.?, nothing, kind, &cleared);
}
