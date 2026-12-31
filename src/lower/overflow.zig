const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

pub const Operation = enum { add, sub, mul };

const Operand = struct {
    value: Value,
    // NOTE: how many bits of a signed integer hold every value the operand can have.
    need: u16,
    negative: bool,
};

const Result = struct {
    value: Value,
    flag: *c.ig_value,
};

pub fn builtin(ctx: *Context, node: u32, arguments: []const u32, operation: Operation) Error!Value {
    const left = try operand(ctx, node, arguments[0]);
    const right = try operand(ctx, node, arguments[1]);
    const out = try expression.rvalue(ctx, arguments[2]);
    const pointer = ctx.types.get(out.type);
    if (pointer.kind != .pointer or ctx.types.get(pointer.child).kind != .integer) {
        return ctx.fail(node, "not a pointer to an integer");
    }

    const kind = ctx.types.plain(pointer.child);
    const target = ctx.types.get(kind);
    const exact = if (operation == .mul) left.need + right.need else @max(left.need, right.need) + 1;
    const result = if (fits(left, target) and fits(right, target))
        try native(ctx, node, left, right, kind, operation)
    else if (exact <= 64)
        try widened(ctx, node, left, right, kind, operation)
    else
        try split(ctx, node, left, right, kind, operation);

    return store(ctx, node, out, pointer.child, result);
}

// NOTE: the builtins named for a type convert both operands to it first.
pub fn typed(ctx: *Context, node: u32, arguments: []const u32, operation: Operation, kind: types.Id) Error!Value {
    const left = Operand{ .value = try fixed(ctx, node, arguments[0], kind), .need = 0, .negative = false };
    const right = Operand{ .value = try fixed(ctx, node, arguments[1], kind), .need = 0, .negative = false };
    const out = try expression.rvalue(ctx, arguments[2]);
    const pointer = ctx.types.get(out.type);
    if (pointer.kind != .pointer or ctx.types.plain(pointer.child) != kind) {
        return ctx.fail(node, "not a pointer to the type of the overflow builtin");
    }
    return store(ctx, node, out, pointer.child, try native(ctx, node, left, right, kind, operation));
}

fn fixed(ctx: *Context, node: u32, source: u32, kind: types.Id) Error!Value {
    return expression.convert(ctx, node, try expression.rvalue(ctx, source), kind);
}

fn store(ctx: *Context, node: u32, out: Value, to: types.Id, result: Result) Error!Value {
    const place = context.Place{ .type = to, .target = .{ .address = out.value.? } };
    _ = try expression.write(ctx, node, place, result.value);
    const ty = try ctx.irType(node, types.bool_type);
    const flag = try ctx.check(node, c.ig_zext(ctx.function.?.builder, result.flag, ty));
    return .{ .type = types.bool_type, .value = flag };
}

fn operand(ctx: *Context, node: u32, source: u32) Error!Operand {
    const value = try expression.rvalue(ctx, source);
    if (!ctx.types.isInteger(value.type)) return ctx.fail(node, "an operand of an overflow builtin must be an integer");

    const found = ctx.types.get(value.type);
    var need: u16 = if (found.kind == .boolean) 2 else found.bits + @intFromBool(!found.signed);
    var negative = found.signed;

    // NOTE: a constant such as `1` usually needs far less than its type, and may then share that of the result.
    if (constant.evaluate(ctx, source)) |known| {
        if (known.value >= 0) {
            need = @min(need, 129 - @as(u16, @clz(known.value)));
            negative = false;
        }
    } else |err| switch (err) {
        error.CompileFailed => {},
        else => return err,
    }
    return .{ .value = value, .need = need, .negative = negative };
}

fn fits(given: Operand, target: types.Type) bool {
    if (target.signed) return given.need <= target.bits;
    return !given.negative and given.need <= target.bits + 1;
}

// NOTE: both operands are values of the result type, so INGOT can tell by itself.
fn native(ctx: *Context, node: u32, left: Operand, right: Operand, kind: types.Id, operation: Operation) Error!Result {
    const b = ctx.function.?.builder;
    const x = (try expression.convert(ctx, node, left.value, kind)).value;
    const y = (try expression.convert(ctx, node, right.value, kind)).value;
    const signed = ctx.types.get(kind).signed;
    const pair = try ctx.check(node, switch (operation) {
        .add => if (signed) c.ig_add_ovf_s(b, x, y) else c.ig_add_ovf_u(b, x, y),
        .sub => if (signed) c.ig_sub_ovf_s(b, x, y) else c.ig_sub_ovf_u(b, x, y),
        .mul => if (signed) c.ig_mul_ovf_s(b, x, y) else c.ig_mul_ovf_u(b, x, y),
    });
    const result = try ctx.check(node, c.ig_extract(b, pair, 0));
    const flag = try ctx.check(node, c.ig_extract(b, pair, 1));
    return .{ .value = .{ .type = kind, .value = result }, .flag = flag };
}

// NOTE: the exact result is a `long`, which only has to be tested against the range of the result type.
fn widened(ctx: *Context, node: u32, left: Operand, right: Operand, kind: types.Id, operation: Operation) Error!Result {
    const b = ctx.function.?.builder;
    const x = (try expression.convert(ctx, node, left.value, types.long_type)).value;
    const y = (try expression.convert(ctx, node, right.value, types.long_type)).value;
    const exact = try ctx.check(node, switch (operation) {
        .add => c.ig_add(b, x, y, 0),
        .sub => c.ig_sub(b, x, y, 0),
        .mul => c.ig_mul(b, x, y, 0),
    });
    const result = try expression.convert(ctx, node, .{ .type = types.long_type, .value = exact }, kind);
    const target = ctx.types.get(kind);
    const long = try ctx.irType(node, types.long_type);

    if (target.bits >= 64) {
        const zero = try ctx.check(node, c.ig_const_int(b, long, 0));
        const below: c_uint = if (target.signed) c.IG_CMP_NE else c.IG_CMP_SLT;
        const tested = if (target.signed) zero else exact;
        return .{ .value = result, .flag = try ctx.check(node, c.ig_icmp(b, @intCast(below), tested, zero)) };
    }

    // NOTE: biasing by the lowest value turns the two ends of a signed range into one unsigned limit.
    const shift: u6 = @intCast(target.bits);
    const bias: i64 = if (target.signed) @as(i64, 1) << (shift - 1) else 0;
    const mask: i64 = (@as(i64, 1) << shift) - 1;
    const biased = try ctx.check(node, c.ig_add(b, exact, try ctx.check(node, c.ig_const_int(b, long, bias)), 0));
    const limit = try ctx.check(node, c.ig_const_int(b, long, mask));
    return .{ .value = result, .flag = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_UGT, biased, limit)) };
}

// NOTE: the exact result can need more bits than any type has, so signs and magnitudes are carried apart.
fn split(ctx: *Context, node: u32, left: Operand, right: Operand, kind: types.Id, operation: Operation) Error!Result {
    const b = ctx.function.?.builder;
    const target = ctx.types.get(kind);
    const widest = @max(target.bits, ctx.types.get(left.value.type).bits, ctx.types.get(right.value.type).bits);
    const bits: u16 = if (widest > 64) 128 else 64;
    const word = if (bits == 128) types.unsigned_int128 else types.unsigned_long;
    const ty = try ctx.irType(node, word);
    const x = (try expression.convert(ctx, node, left.value, word)).value.?;
    const y = (try expression.convert(ctx, node, right.value, word)).value.?;

    const zero = try ctx.check(node, c.ig_const_int(b, ty, 0));
    const one = try ctx.check(node, c.ig_const_int(b, ty, 1));
    const ones = try ctx.check(node, c.ig_const_int(b, ty, -1));
    const unused = try ctx.check(node, c.ig_const_int(b, ty, bits - target.bits));
    const mask = try ctx.check(node, c.ig_lshr(b, ones, unused, 0));
    const top = try ctx.check(node, c.ig_const_int(b, ty, target.bits - 1));
    const bias = if (target.signed) try ctx.check(node, c.ig_shl(b, one, top, 0)) else zero;

    const bit = c.ig_type_int(ctx.context, 1);
    const never = try ctx.check(node, c.ig_const_int(b, bit, 0));
    const x_negative = if (left.negative) try ctx.check(node, c.ig_icmp(b, c.IG_CMP_SLT, x, zero)) else never;
    const y_negative = if (right.negative) try ctx.check(node, c.ig_icmp(b, c.IG_CMP_SLT, y, zero)) else never;

    var low: *c.ig_value = undefined;
    var flag: *c.ig_value = undefined;
    if (operation == .mul) {
        const x_magnitude = try magnitude(ctx, node, x, x_negative, zero);
        const y_magnitude = try magnitude(ctx, node, y, y_negative, zero);
        const pair = try ctx.check(node, c.ig_mul_ovf_u(b, x_magnitude, y_magnitude));
        const product = try ctx.check(node, c.ig_extract(b, pair, 0));
        const negative = try ctx.check(node, c.ig_xor(b, x_negative, y_negative, 0));
        low = try magnitude(ctx, node, product, negative, zero);

        const positive_limit = try ctx.check(node, c.ig_sub(b, mask, bias, 0));
        const limit = try ctx.check(node, c.ig_select(b, negative, bias, positive_limit));
        const beyond = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_UGT, product, limit));
        flag = try ctx.check(node, c.ig_or(b, try ctx.check(node, c.ig_extract(b, pair, 1)), beyond, 0));
    } else {
        const pair = try ctx.check(node, if (operation == .add) c.ig_add_ovf_u(b, x, y) else c.ig_sub_ovf_u(b, x, y));
        low = try ctx.check(node, c.ig_extract(b, pair, 0));
        const carry = try ctx.check(node, c.ig_extract(b, pair, 1));
        const shifted = try ctx.check(node, c.ig_add_ovf_u(b, low, bias));
        const biased = try ctx.check(node, c.ig_extract(b, shifted, 0));
        const carried = try ctx.check(node, c.ig_extract(b, shifted, 1));

        // NOTE: the word above `low` is zero when the carries into it equal the signs taken from it.
        const gained = try count(ctx, node, if (operation == .add) carry else y_negative, carried);
        const lost = try count(ctx, node, x_negative, if (operation == .add) y_negative else carry);
        const high = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_NE, gained, lost));
        const beyond = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_UGT, biased, mask));
        flag = try ctx.check(node, c.ig_or(b, high, beyond, 0));
    }
    const result = try expression.convert(ctx, node, .{ .type = word, .value = low }, kind);
    return .{ .value = result, .flag = flag };
}

fn magnitude(ctx: *Context, node: u32, value: *c.ig_value, negative: *c.ig_value, zero: *c.ig_value) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const negated = try ctx.check(node, c.ig_sub(b, zero, value, 0));
    return ctx.check(node, c.ig_select(b, negative, negated, value));
}

fn count(ctx: *Context, node: u32, first: *c.ig_value, second: *c.ig_value) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const ty = try ctx.irType(node, types.int_type);
    const x = try ctx.check(node, c.ig_zext(b, first, ty));
    const y = try ctx.check(node, c.ig_zext(b, second, ty));
    return ctx.check(node, c.ig_add(b, x, y, 0));
}
