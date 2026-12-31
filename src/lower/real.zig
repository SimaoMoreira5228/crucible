const std = @import("std");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const extended = @import("../sema/extended.zig");
const constant = @import("constant.zig");
const declaration = @import("declaration.zig");
const literal = @import("literal.zig");
const expression = @import("expression.zig");

const Context = context.Context;
const Error = context.Error;
const Extended = extended.Extended;

// NOTE: an arithmetic constant of `type`. The field that holds it follows from the type.
pub const Number = struct {
    type: types.Id,
    integer: i128 = 0,
    narrow: f64 = 0,
    wide: Extended = .zero,
};

// NOTE: whether a constant expression has a floating operand, which the integer evaluator does not read.
pub fn isReal(ctx: *Context, node: u32) Error!bool {
    switch (ctx.tag(node)) {
        .number => return literal.isFloating(ctx.token(node).text),
        .size_of, .align_of, .offset_of, .types_compatible, .string => return false,
        .cast => {
            const parts = try ctx.children(node);
            if (ctx.types.isFloating(try declaration.typeName(ctx, parts[0]))) return true;
            return isReal(ctx, parts[1]);
        },
        .call => {
            if (try constant.chosenExpression(ctx, node)) |chosen| return isReal(ctx, chosen);
            return special(ctx, node) != null;
        },
        .generic => return isReal(ctx, try expression.generic(ctx, node)),
        else => {
            for (try ctx.children(node)) |child| {
                if (try isReal(ctx, child)) return true;
            }
            return false;
        },
    }
}

// NOTE: the builtins that stand for an infinity or a NaN.
fn special(ctx: *Context, node: u32) ?Number {
    const parts = ctx.children(node) catch return null;
    if (parts.len == 0 or ctx.tag(parts[0]) != .identifier) return null;
    const name = ctx.token(parts[0]).text;
    if (!std.mem.startsWith(u8, name, "__builtin_")) return null;

    const rest = name["__builtin_".len..];
    const found = [_]struct { []const u8, types.Id, bool }{
        .{ "inf", types.double_type, false },      .{ "inff", types.float_type, false },
        .{ "infl", types.long_double, false },     .{ "huge_val", types.double_type, false },
        .{ "huge_valf", types.float_type, false }, .{ "huge_vall", types.long_double, false },
        .{ "nan", types.double_type, true },       .{ "nanf", types.float_type, true },
        .{ "nanl", types.long_double, true },
    };
    for (found) |entry| {
        if (!std.mem.eql(u8, rest, entry[0])) continue;
        const value = if (entry[2]) std.math.nan(f64) else std.math.inf(f64);
        return .{ .type = entry[1], .narrow = value, .wide = if (entry[2]) .nan else .infinity };
    }
    return null;
}

pub fn convert(ctx: *Context, node: u32, from: Number, kind: types.Id) Error!Number {
    const target = ctx.types.get(kind);
    const source = ctx.types.get(from.type);
    var result = Number{ .type = kind };

    if (target.kind == .boolean) {
        result.integer = @intFromBool(truth(ctx, from));
    } else if (target.kind == .integer) {
        if (source.kind != .floating) {
            result.integer = constant.fit(ctx, kind, from.integer);
        } else {
            result.integer = try truncate(ctx, node, from, kind);
        }
    } else if (target.kind != .floating) {
        return ctx.fail(node, "not an arithmetic constant expression");
    } else if (ctx.isExtended(kind)) {
        if (ctx.isExtended(from.type)) {
            result.wide = from.wide;
        } else if (source.kind == .floating) {
            result.wide = .fromDouble(from.narrow);
        } else if (source.signed) {
            result.wide = .fromSigned(from.integer);
        } else {
            result.wide = .fromInt(@bitCast(from.integer), false);
        }
    } else if (kind == types.float_type or target.bits == 32) {
        const value: f32 = if (ctx.isExtended(from.type))
            from.wide.toSingle()
        else if (source.kind == .floating)
            @floatCast(from.narrow)
        else if (source.signed)
            @floatFromInt(from.integer)
        else
            @floatFromInt(@as(u128, @bitCast(from.integer)));
        result.narrow = value;
    } else {
        result.narrow = if (ctx.isExtended(from.type))
            from.wide.toDouble()
        else if (source.kind == .floating)
            from.narrow
        else if (source.signed)
            @floatFromInt(from.integer)
        else
            @floatFromInt(@as(u128, @bitCast(from.integer)));
    }
    return result;
}

// NOTE: a floating value converted to an integer type, which is undefined when its integer part does not fit.
fn truncate(ctx: *Context, node: u32, from: Number, kind: types.Id) Error!i128 {
    const message = "a floating constant does not fit the integer type";
    const value = if (ctx.isExtended(from.type)) from.wide else Extended.fromDouble(from.narrow);
    const magnitude = value.magnitude() orelse return ctx.fail(node, message);
    const target = ctx.types.get(kind);

    // NOTE: the bits of the type that are not its sign.
    const width = target.bits - @intFromBool(target.signed);
    const above: u128 = if (width >= 128) 0 else magnitude >> @intCast(width);
    const negative = value.negative and magnitude != 0;
    if (negative) {
        if (!target.signed or magnitude > @as(u128, 1) << @intCast(width)) return ctx.fail(node, message);
    } else if (above != 0) {
        return ctx.fail(node, message);
    }
    return @bitCast(if (negative) 0 -% magnitude else magnitude);
}

pub fn truth(ctx: *const Context, value: Number) bool {
    if (ctx.isExtended(value.type)) return !value.wide.isZero();
    if (ctx.types.get(value.type).kind == .floating) return value.narrow != 0;
    return value.integer != 0;
}

pub fn evaluate(ctx: *Context, node: u32) Error!Number {
    if (!try isReal(ctx, node)) {
        const found = try constant.evaluate(ctx, node);
        return .{ .type = found.type, .integer = found.value };
    }
    switch (ctx.tag(node)) {
        .number => {
            if (literal.isImaginary(ctx.token(node).text)) return ctx.fail(node, "not an arithmetic constant expression");
            const found = try literal.float(ctx, node);
            return .{ .type = found.type, .narrow = found.value, .wide = found.wide };
        },
        .unary => return unary(ctx, node),
        .binary => return binary(ctx, node),
        .cast => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            return convert(ctx, node, try evaluate(ctx, parts[1]), kind);
        },
        .conditional => {
            const parts = try ctx.children(node);
            if (parts.len != 3) return ctx.fail(node, "not a constant expression");
            const chosen: usize = if (truth(ctx, try evaluate(ctx, parts[0]))) 1 else 2;
            const found = try evaluate(ctx, parts[chosen]);
            const other = try expression.typeOf(ctx, parts[3 - chosen]);
            if (!ctx.types.isArithmetic(other)) return ctx.fail(node, "not an arithmetic constant expression");
            return convert(ctx, node, found, ctx.types.common(found.type, other));
        },
        .generic => return evaluate(ctx, try expression.generic(ctx, node)),
        .call => {
            if (try constant.chosenExpression(ctx, node)) |chosen| return evaluate(ctx, chosen);
            return special(ctx, node) orelse ctx.fail(node, "not a constant expression");
        },
        else => return ctx.fail(node, "not a constant expression"),
    }
}

fn integral(found: constant.Constant) Number {
    return .{ .type = found.type, .integer = found.value };
}

fn unary(ctx: *Context, node: u32) Error!Number {
    var value = try evaluate(ctx, (try ctx.children(node))[0]);
    // NOTE: a floating operand may be further down, under a cast to an integer type.
    if (ctx.types.isInteger(value.type)) {
        return integral(try constant.unary(ctx, node, .{ .value = value.integer, .type = value.type }));
    }
    const text = ctx.token(node).text;
    if (std.mem.eql(u8, text, "!")) return .{ .type = types.int_type, .integer = @intFromBool(!truth(ctx, value)) };
    if (std.mem.eql(u8, text, "+")) return value;
    if (!std.mem.eql(u8, text, "-")) return ctx.fail(node, "not a constant expression");
    value.narrow = -value.narrow;
    value.wide = value.wide.negate();
    return value;
}

fn binary(ctx: *Context, node: u32) Error!Number {
    const parts = try ctx.children(node);
    const text = ctx.token(node).text;
    const eql = std.mem.eql;
    const left = try evaluate(ctx, parts[0]);

    if (eql(u8, text, "&&") or eql(u8, text, "||")) {
        const first = truth(ctx, left);
        const decided = first == eql(u8, text, "||");
        const result = if (decided) first else truth(ctx, try evaluate(ctx, parts[1]));
        return .{ .type = types.int_type, .integer = @intFromBool(result) };
    }

    const right = try evaluate(ctx, parts[1]);
    const kind = ctx.types.common(left.type, right.type);
    if (!ctx.types.isFloating(kind)) {
        const x = constant.Constant{ .value = left.integer, .type = left.type };
        const y = constant.Constant{ .value = right.integer, .type = right.type };
        return integral(try constant.arithmetic(ctx, node, x, y));
    }
    const a = try convert(ctx, node, left, kind);
    const b = try convert(ctx, node, right, kind);
    const wide = ctx.isExtended(kind);

    const comparisons = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=" };
    for (comparisons, 0..) |operator, index| {
        if (!eql(u8, text, operator)) continue;
        const order: ?std.math.Order = if (wide)
            Extended.order(a.wide, b.wide)
        else if (std.math.isNan(a.narrow) or std.math.isNan(b.narrow))
            null
        else
            std.math.order(a.narrow, b.narrow);
        const found = order orelse return .{ .type = types.int_type, .integer = @intFromBool(index == 1) };
        const result = switch (index) {
            0 => found == .eq,
            1 => found != .eq,
            2 => found == .lt,
            3 => found == .gt,
            4 => found != .gt,
            else => found != .lt,
        };
        return .{ .type = types.int_type, .integer = @intFromBool(result) };
    }

    if (text.len != 1 or std.mem.findScalar(u8, "+-*/", text[0]) == null) {
        return ctx.fail(node, "not a constant expression");
    }
    var result = Number{ .type = kind };
    if (wide) {
        result.wide = switch (text[0]) {
            '+' => Extended.add(a.wide, b.wide),
            '-' => Extended.subtract(a.wide, b.wide),
            '*' => Extended.multiply(a.wide, b.wide),
            else => Extended.divide(a.wide, b.wide),
        };
        return result;
    }
    result.narrow = switch (text[0]) {
        '+' => a.narrow + b.narrow,
        '-' => a.narrow - b.narrow,
        '*' => a.narrow * b.narrow,
        else => a.narrow / b.narrow,
    };
    if (ctx.types.get(kind).bits == 32) result.narrow = @as(f32, @floatCast(result.narrow));
    return result;
}
