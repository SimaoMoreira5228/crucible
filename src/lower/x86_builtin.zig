const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const builtin = @import("builtin.zig");
const control = @import("control.zig");
const vector = @import("vector.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

const Shift = enum { left, right, arithmetic };

// NOTE: the SSE builtins that the system headers cannot write as C, spelled without `__builtin_ia32_`.
// Null when the name is not one that is handled here.
pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const eql = std.mem.eql;
    const shifts = [_]struct { []const u8, types.Id, Shift }{
        .{ "psllwi128", types.short_type, .left },       .{ "pslldi128", types.int_type, .left },
        .{ "psllqi128", types.long_type, .left },        .{ "psrlwi128", types.short_type, .right },
        .{ "psrldi128", types.int_type, .right },        .{ "psrlqi128", types.long_type, .right },
        .{ "psrawi128", types.short_type, .arithmetic }, .{ "psradi128", types.int_type, .arithmetic },
    };
    for (shifts) |entry| {
        if (eql(u8, name, entry[0]) and arguments.len == 2) return try shift(ctx, node, arguments, entry[1], entry[2]);
    }
    const lanes = [_]struct { []const u8, types.Id }{
        .{ "v16qi", types.char_type }, .{ "v8hi", types.short_type }, .{ "v4si", types.int_type },
        .{ "v2di", types.long_type },  .{ "v4sf", types.float_type }, .{ "v2df", types.double_type },
    };
    for (lanes) |entry| {
        if (std.mem.startsWith(u8, name, "vec_ext_") and eql(u8, name["vec_ext_".len..], entry[0]) and arguments.len == 2) {
            return try extract(ctx, node, arguments, entry[1]);
        }
        if (std.mem.startsWith(u8, name, "vec_set_") and eql(u8, name["vec_set_".len..], entry[0]) and arguments.len == 3) {
            return try insert(ctx, node, arguments, entry[1]);
        }
    }
    if (eql(u8, name, "pmovmskb128") and arguments.len == 1) return try byteMask(ctx, node, arguments[0]);
    if (eql(u8, name, "movmskps") and arguments.len == 1) return try signMask(ctx, node, arguments[0], types.int_type);
    if (eql(u8, name, "movmskpd") and arguments.len == 1) return try signMask(ctx, node, arguments[0], types.long_type);
    if (eql(u8, name, "pmuludq128") and arguments.len == 2) return try widenMultiply(ctx, node, arguments);
    if (eql(u8, name, "pshufd") and arguments.len == 2) return try shuffle(ctx, node, arguments);
    if (eql(u8, name, "pandn128") and arguments.len == 2) return try andNot(ctx, node, arguments);
    if (eql(u8, name, "prefetch") and arguments.len > 0) {
        // NOTE: a hint, so only the address is evaluated.
        _ = try expression.rvalue(ctx, arguments[0]);
        return Value{ .type = types.void_type };
    }
    return null;
}

fn shape(ctx: *Context, node: u32, element: types.Id) Error!types.Id {
    return vector.declare(ctx, node, element, 16);
}

fn operand(ctx: *Context, node: u32, argument: u32, element: types.Id) Error!*c.ig_value {
    return builtin.argument(ctx, argument, try shape(ctx, node, element));
}

fn number(ctx: *Context, node: u32, kind: types.Id, value: i64) Error!*c.ig_value {
    return (try expression.integer(ctx, node, kind, value)).value.?;
}

// NOTE: puts a vector in memory, where lanes can be reached by an index that is not constant.
fn spill(ctx: *Context, node: u32, value: *c.ig_value) Error!*c.ig_value {
    const address = try control.allocate(ctx, node, 16, 16);
    _ = try ctx.check(node, c.ig_store(ctx.function.?.builder, address, value, 0, 0));
    return address;
}

fn laneAddress(ctx: *Context, node: u32, base: *c.ig_value, index: *c.ig_value, element: types.Id) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const size = ctx.types.size(element).?;
    const wrapped = try ctx.check(node, c.ig_and(b, index, try number(ctx, node, types.long_type, @intCast(16 / size - 1)), 0));
    const offset = try ctx.check(node, c.ig_mul(b, wrapped, try number(ctx, node, types.long_type, @intCast(size)), 0));
    return ctx.check(node, c.ig_ptradd(b, base, offset, 0));
}

fn extract(ctx: *Context, node: u32, arguments: []const u32, element: types.Id) Error!Value {
    const base = try spill(ctx, node, try operand(ctx, node, arguments[0], element));
    const index = try builtin.argument(ctx, arguments[1], types.long_type);
    const address = try laneAddress(ctx, node, base, index, element);
    const ty = try ctx.irType(node, element);
    return .{ .type = element, .value = try ctx.check(node, c.ig_load(ctx.function.?.builder, ty, address, 0, 0)) };
}

fn insert(ctx: *Context, node: u32, arguments: []const u32, element: types.Id) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, element);
    const base = try spill(ctx, node, try builtin.argument(ctx, arguments[0], kind));
    const value = try builtin.argument(ctx, arguments[1], element);
    const index = try builtin.argument(ctx, arguments[2], types.long_type);
    _ = try ctx.check(node, c.ig_store(b, try laneAddress(ctx, node, base, index, element), value, 0, 0));
    const ty = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_load(b, ty, base, 0, 0)) };
}

// NOTE: a count of the lane width or more clears a logical shift and repeats the sign in an arithmetic one.
fn shift(ctx: *Context, node: u32, arguments: []const u32, element: types.Id, direction: Shift) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, element);
    const value = try builtin.argument(ctx, arguments[0], kind);
    const count = try builtin.argument(ctx, arguments[1], types.unsigned_int);
    const width = ctx.types.get(element).bits;
    const limit = try number(ctx, node, types.unsigned_int, width);
    const inside = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_ULT, count, limit));
    const last = try number(ctx, node, types.unsigned_int, width - 1);
    const clamped = try ctx.check(node, c.ig_select(b, inside, count, last));
    const given = Value{ .type = types.unsigned_int, .value = clamped };
    const amount = (try expression.convert(ctx, node, given, element)).value.?;
    const ty = try ctx.irType(node, kind);
    const amounts = try ctx.check(node, c.ig_splat(b, amount, ty));
    var result = try ctx.check(node, switch (direction) {
        .left => c.ig_shl(b, value, amounts, 0),
        .right => c.ig_lshr(b, value, amounts, 0),
        .arithmetic => c.ig_ashr(b, value, amounts, 0),
    });
    if (direction != .arithmetic) {
        const all = try number(ctx, node, element, -1);
        const none = try number(ctx, node, element, 0);
        const keep = try ctx.check(node, c.ig_select(b, inside, all, none));
        result = try ctx.check(node, c.ig_and(b, result, try ctx.check(node, c.ig_splat(b, keep, ty)), 0));
    }
    return .{ .type = kind, .value = result };
}

// NOTE: the top bit of each byte, eight at a time: the multiplication brings them together in the top byte.
fn byteMask(ctx: *Context, node: u32, argument: u32) Error!Value {
    const b = ctx.function.?.builder;
    const base = try spill(ctx, node, try operand(ctx, node, argument, types.signed_char));
    const long = try ctx.irType(node, types.unsigned_long);
    const tops = try number(ctx, node, types.unsigned_long, @bitCast(@as(u64, 0x8080808080808080)));
    const gather = try number(ctx, node, types.unsigned_long, 0x0002040810204081);
    const amount = try number(ctx, node, types.unsigned_long, 56);

    var halves: [2]*c.ig_value = undefined;
    for (&halves, 0..) |*half, index| {
        const address = try expression.offset(ctx, node, base, index * 8);
        const word = try ctx.check(node, c.ig_load(b, long, address, 0, 0));
        const masked = try ctx.check(node, c.ig_and(b, word, tops, 0));
        const gathered = try ctx.check(node, c.ig_mul(b, masked, gather, 0));
        half.* = try ctx.check(node, c.ig_lshr(b, gathered, amount, 0));
    }
    const eight = try number(ctx, node, types.unsigned_long, 8);
    const high = try ctx.check(node, c.ig_shl(b, halves[1], eight, 0));
    const both = try ctx.check(node, c.ig_or(b, halves[0], high, 0));
    const narrow = try ctx.irType(node, types.int_type);
    return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_trunc(b, both, narrow)) };
}

fn signMask(ctx: *Context, node: u32, argument: u32, element: types.Id) Error!Value {
    const b = ctx.function.?.builder;
    const given = try expression.rvalue(ctx, argument);
    const value = try expression.convert(ctx, node, given, try shape(ctx, node, element));
    const width = ctx.types.get(element).bits;
    const top = try number(ctx, node, element, width - 1);
    const narrow = try ctx.irType(node, types.int_type);
    var result = try number(ctx, node, types.int_type, 0);
    for (0..128 / width) |index| {
        const lane = try ctx.check(node, c.ig_extract_lane(b, value.value, @intCast(index)));
        var bit = try ctx.check(node, c.ig_lshr(b, lane, top, 0));
        if (width > 32) bit = try ctx.check(node, c.ig_trunc(b, bit, narrow));
        const amount = try number(ctx, node, types.int_type, @intCast(index));
        result = try ctx.check(node, c.ig_or(b, result, try ctx.check(node, c.ig_shl(b, bit, amount, 0)), 0));
    }
    return .{ .type = types.int_type, .value = result };
}

fn andNot(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, types.long_type);
    var sides: [2]*c.ig_value = undefined;
    for (&sides, arguments) |*side, argument| {
        const given = try expression.rvalue(ctx, argument);
        side.* = (try expression.convert(ctx, node, given, kind)).value.?;
    }
    const ones = try ctx.check(node, c.ig_splat(b, try number(ctx, node, types.long_type, -1), try ctx.irType(node, kind)));
    const inverted = try ctx.check(node, c.ig_xor(b, sides[0], ones, 0));
    return .{ .type = kind, .value = try ctx.check(node, c.ig_and(b, inverted, sides[1], 0)) };
}

// NOTE: multiplies the even 32 bit lanes into 64 bit ones.
fn widenMultiply(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, types.long_type);
    const low = try number(ctx, node, types.long_type, 0xffffffff);
    const mask = try ctx.check(node, c.ig_splat(b, low, try ctx.irType(node, kind)));
    var sides: [2]*c.ig_value = undefined;
    for (&sides, arguments) |*side, argument| {
        const given = try expression.rvalue(ctx, argument);
        const value = try expression.convert(ctx, node, given, kind);
        side.* = try ctx.check(node, c.ig_and(b, value.value, mask, 0));
    }
    return .{ .type = kind, .value = try ctx.check(node, c.ig_mul(b, sides[0], sides[1], 0)) };
}

fn shuffle(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, types.int_type);
    const base = try spill(ctx, node, try builtin.argument(ctx, arguments[0], kind));
    const order = try builtin.argument(ctx, arguments[1], types.long_type);
    const ty = try ctx.irType(node, kind);
    const lane_type = try ctx.irType(node, types.int_type);
    var result: ?*c.ig_value = null;
    for (0..4) |index| {
        const amount = try number(ctx, node, types.long_type, @intCast(index * 2));
        const chosen = try ctx.check(node, c.ig_lshr(b, order, amount, 0));
        const address = try laneAddress(ctx, node, base, chosen, types.int_type);
        const lane = try ctx.check(node, c.ig_load(b, lane_type, address, 0, 0));
        result = try ctx.check(node, if (result) |partial|
            c.ig_insert(b, partial, lane, @intCast(index))
        else
            c.ig_splat(b, lane, ty));
    }
    return .{ .type = kind, .value = result.? };
}
