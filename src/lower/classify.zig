const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const expression = @import("expression.zig");
const builtin = @import("builtin.zig");
const types = @import("../sema/types.zig");

const Context = context.Context;
const Value = context.Value;
const Error = context.Error;

const Test = enum { nan, infinite, infinite_sign, finite, normal, sign };

const tests = std.StaticStringMap(Test).initComptime(.{
    .{ "isnan", .nan },
    .{ "isnanf", .nan },
    .{ "isnanl", .nan },
    .{ "isinf", .infinite },
    .{ "isinff", .infinite },
    .{ "isinfl", .infinite },
    .{ "isinf_sign", .infinite_sign },
    .{ "isfinite", .finite },
    .{ "isnormal", .normal },
    .{ "signbit", .sign },
    .{ "signbitf", .sign },
    .{ "signbitl", .sign },
});

const Relation = enum { greater, greater_equal, less, less_equal, less_greater, unordered };

const relations = std.StaticStringMap(Relation).initComptime(.{
    .{ "isgreater", .greater },
    .{ "isgreaterequal", .greater_equal },
    .{ "isless", .less },
    .{ "islessequal", .less_equal },
    .{ "islessgreater", .less_greater },
    .{ "isunordered", .unordered },
});

// NOTE: null when the name is not a floating point classification builtin.
pub fn call(ctx: *Context, node: u32, rest: []const u8, arguments: []const u32) Error!?Value {
    if (tests.get(rest)) |found| {
        if (arguments.len != 1) return ctx.fail(node, "expected one floating argument");
        return try classify(ctx, node, found, arguments[0]);
    }
    if (relations.get(rest)) |found| {
        if (arguments.len != 2) return ctx.fail(node, "expected two arguments");
        return try relate(ctx, node, found, arguments[0], arguments[1]);
    }
    if (std.mem.eql(u8, rest, "fpclassify")) {
        if (arguments.len != 6) return ctx.fail(node, "expected five classes and a value");
        return try category(ctx, node, arguments);
    }
    return null;
}

fn floating(ctx: *Context, node: u32) Error!Value {
    const value = try expression.rvalue(ctx, node);
    if (ctx.types.get(value.type).kind != .floating) return ctx.fail(node, "expected a floating argument");
    return value;
}

fn constantOf(ctx: *Context, node: u32, kind: types.Id, value: f64) Error!*c.ig_value {
    return (try builtin.floatingConstant(ctx, node, kind, value)).value.?;
}

fn smallestNormal(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_value {
    if (ctx.isExtended(kind)) return ctx.extendedConstant(node, .{ .exponent = 1, .mantissa = 1 << 63 });
    const single = ctx.types.get(kind).bits == 32;
    return constantOf(ctx, node, kind, if (single) std.math.floatMin(f32) else std.math.floatMin(f64));
}

fn compare(ctx: *Context, node: u32, predicate: c_int, left: *c.ig_value, right: *c.ig_value) Error!*c.ig_value {
    return ctx.check(node, c.ig_fcmp(ctx.function.?.builder, @intCast(predicate), left, right));
}

fn widen(ctx: *Context, node: u32, bit: *c.ig_value) Error!*c.ig_value {
    const ty = try ctx.irType(node, types.int_type);
    return ctx.check(node, c.ig_zext(ctx.function.?.builder, bit, ty));
}

fn magnitude(ctx: *Context, node: u32, value: *c.ig_value) Error!*c.ig_value {
    return ctx.check(node, c.ig_fabs(ctx.function.?.builder, value, 0));
}

// NOTE: converting to double keeps the sign of every value, NaN and underflow included.
fn signOf(ctx: *Context, node: u32, value: Value) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const single = !ctx.isExtended(value.type) and ctx.types.get(value.type).bits == 32;
    const kind = if (single) types.float_type else types.double_type;
    const converted = try expression.convert(ctx, node, value, kind);

    const integer = try ctx.irType(node, if (single) types.int_type else types.long_long);
    const bits = try ctx.check(node, c.ig_bitcast(b, converted.value.?, integer));
    const zero = try ctx.check(node, c.ig_const_int(b, integer, 0));
    return ctx.check(node, c.ig_icmp(b, c.IG_CMP_SLT, bits, zero));
}

fn classify(ctx: *Context, node: u32, what: Test, argument: u32) Error!Value {
    const value = try floating(ctx, argument);
    const b = ctx.function.?.builder;
    const x = value.value.?;
    const infinity = std.math.inf(f64);

    const result = switch (what) {
        .nan => try widen(ctx, node, try compare(ctx, node, c.IG_CMP_UNO, x, x)),
        .infinite => blk: {
            const limit = try constantOf(ctx, node, value.type, infinity);
            const bit = try compare(ctx, node, c.IG_CMP_OEQ, try magnitude(ctx, node, x), limit);
            break :blk try widen(ctx, node, bit);
        },
        .infinite_sign => blk: {
            const positive = try constantOf(ctx, node, value.type, infinity);
            const negative = try constantOf(ctx, node, value.type, -infinity);
            const above = try widen(ctx, node, try compare(ctx, node, c.IG_CMP_OEQ, x, positive));
            const below = try widen(ctx, node, try compare(ctx, node, c.IG_CMP_OEQ, x, negative));
            break :blk try ctx.check(node, c.ig_sub(b, above, below, 0));
        },
        .finite => blk: {
            const limit = try constantOf(ctx, node, value.type, infinity);
            const bit = try compare(ctx, node, c.IG_CMP_OLT, try magnitude(ctx, node, x), limit);
            break :blk try widen(ctx, node, bit);
        },
        .normal => blk: {
            const size = try magnitude(ctx, node, x);
            const lowest = try smallestNormal(ctx, node, value.type);
            const limit = try constantOf(ctx, node, value.type, infinity);
            const above = try compare(ctx, node, c.IG_CMP_OGE, size, lowest);
            const below = try compare(ctx, node, c.IG_CMP_OLT, size, limit);
            break :blk try widen(ctx, node, try ctx.check(node, c.ig_and(b, above, below, 0)));
        },
        .sign => try widen(ctx, node, try signOf(ctx, node, value)),
    };

    return .{ .type = types.int_type, .value = result };
}

fn relate(ctx: *Context, node: u32, what: Relation, first: u32, second: u32) Error!Value {
    const left = try expression.rvalue(ctx, first);
    const right = try expression.rvalue(ctx, second);
    if (!ctx.types.isArithmetic(left.type) or !ctx.types.isArithmetic(right.type)) {
        return ctx.fail(node, "invalid operands");
    }
    const kind = ctx.types.common(left.type, right.type);
    if (ctx.types.get(kind).kind != .floating) return ctx.fail(node, "expected a floating argument");

    const x = (try expression.convert(ctx, node, left, kind)).value.?;
    const y = (try expression.convert(ctx, node, right, kind)).value.?;
    const predicate: c_int = switch (what) {
        .greater => c.IG_CMP_OGT,
        .greater_equal => c.IG_CMP_OGE,
        .less => c.IG_CMP_OLT,
        .less_equal => c.IG_CMP_OLE,
        .less_greater => c.IG_CMP_ONE,
        .unordered => c.IG_CMP_UNO,
    };

    const bit = try compare(ctx, node, predicate, x, y);
    return .{ .type = types.int_type, .value = try widen(ctx, node, bit) };
}

// NOTE: the classes are tried from the last to the first, so that the earliest test that holds wins.
fn category(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    var classes: [5]*c.ig_value = undefined;
    for (&classes, arguments[0..5]) |*class, argument| {
        class.* = try builtin.argument(ctx, argument, types.int_type);
    }

    const value = try floating(ctx, arguments[5]);
    const b = ctx.function.?.builder;
    const x = value.value.?;
    const size = try magnitude(ctx, node, x);
    const zero = try constantOf(ctx, node, value.type, 0);
    const lowest = try smallestNormal(ctx, node, value.type);
    const limit = try constantOf(ctx, node, value.type, std.math.inf(f64));

    const nan, const infinite, const normal, const subnormal, const none = classes;
    const is_zero = try compare(ctx, node, c.IG_CMP_OEQ, size, zero);
    const is_normal = try compare(ctx, node, c.IG_CMP_OGE, size, lowest);
    const is_infinite = try compare(ctx, node, c.IG_CMP_OEQ, size, limit);
    const is_nan = try compare(ctx, node, c.IG_CMP_UNO, x, x);

    var result = try ctx.check(node, c.ig_select(b, is_zero, none, subnormal));
    result = try ctx.check(node, c.ig_select(b, is_normal, normal, result));
    result = try ctx.check(node, c.ig_select(b, is_infinite, infinite, result));
    result = try ctx.check(node, c.ig_select(b, is_nan, nan, result));
    return .{ .type = types.int_type, .value = result };
}
