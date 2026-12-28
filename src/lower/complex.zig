const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const control = @import("control.zig");
const constant = @import("constant.zig");
const real = @import("real.zig");
const literal = @import("literal.zig");
const record = @import("record.zig");
const declaration = @import("declaration.zig");
const expression = @import("expression.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: a complex value is carried as the address of its real part, with the imaginary one after it, and
// travels through calls as the struct of the two does.
pub fn is(ctx: *const Context, kind: types.Id) bool {
    return ctx.types.get(kind).kind == .complex;
}

pub fn partType(ctx: *const Context, kind: types.Id) types.Id {
    return if (ctx.types.get(kind).bits == 64) types.float_type else types.double_type;
}

pub fn of(part: types.Id) types.Id {
    return if (part == types.float_type) types.complex_float else types.complex_double;
}

pub fn address(ctx: *Context, node: u32, value: Value, second: bool) Error!*c.ig_value {
    const size = ctx.types.size(partType(ctx, value.type)).?;
    return expression.offset(ctx, node, value.value.?, if (second) size else 0);
}

pub fn read(ctx: *Context, node: u32, value: Value, second: bool) Error!Value {
    const part = partType(ctx, value.type);
    const ty = try ctx.irType(node, part);
    const from = try address(ctx, node, value, second);
    const loaded = try ctx.check(node, c.ig_load(ctx.function.?.builder, ty, from, 0, 0));
    return .{ .type = part, .value = loaded };
}

fn make(ctx: *Context, node: u32, kind: types.Id, first: *c.ig_value, second: *c.ig_value) Error!Value {
    _ = try ctx.irType(node, kind);
    const size = ctx.types.size(kind).?;
    var result = Value{ .type = kind, .value = try control.allocate(ctx, node, size, ctx.types.alignment(kind)) };
    const builder = ctx.function.?.builder;
    _ = try ctx.check(node, c.ig_store(builder, try address(ctx, node, result, false), first, 0, 0));
    _ = try ctx.check(node, c.ig_store(builder, try address(ctx, node, result, true), second, 0, 0));
    result.type = kind;
    return result;
}

pub fn convert(ctx: *Context, node: u32, from: Value, to: types.Id) Error!Value {
    if (!is(ctx, to)) {
        _ = try ctx.irType(node, from.type);
        if (ctx.types.get(to).kind == .boolean) {
            const set = try truth(ctx, node, from);
            const ty = try ctx.irType(node, to);
            return .{ .type = to, .value = try ctx.check(node, c.ig_zext(ctx.function.?.builder, set, ty)) };
        }
        if (!ctx.types.isArithmetic(to)) return ctx.fail(node, "unsupported conversion");
        return expression.convert(ctx, node, try read(ctx, node, from, false), to);
    }
    _ = try ctx.irType(node, to);
    const part = partType(ctx, to);
    if (is(ctx, from.type)) {
        _ = try ctx.irType(node, from.type);
        if (partType(ctx, from.type) == part) return .{ .type = to, .value = from.value };
        const first = try expression.convert(ctx, node, try read(ctx, node, from, false), part);
        const second = try expression.convert(ctx, node, try read(ctx, node, from, true), part);
        return make(ctx, node, to, first.value.?, second.value.?);
    }
    if (!ctx.types.isArithmetic(from.type)) return ctx.fail(node, "unsupported conversion");
    const first = try expression.convert(ctx, node, from, part);
    return make(ctx, node, to, first.value.?, try ctx.floatingZero(node, part));
}

pub fn imaginary(ctx: *Context, node: u32, part: types.Id, value: *c.ig_value) Error!Value {
    return make(ctx, node, of(part), try ctx.floatingZero(node, part), value);
}

pub fn truth(ctx: *Context, node: u32, value: Value) Error!*c.ig_value {
    const first = try expression.truth(ctx, node, try read(ctx, node, value, false));
    const second = try expression.truth(ctx, node, try read(ctx, node, value, true));
    return ctx.check(node, c.ig_or(ctx.function.?.builder, first, second, 0));
}

pub fn binary(ctx: *Context, node: u32, text: []const u8, left: Value, right: Value) Error!Value {
    for ([_]Value{ left, right }) |operand| {
        if (!is(ctx, operand.type) and !ctx.types.isArithmetic(operand.type)) return ctx.fail(node, "invalid operands");
    }
    const kind = ctx.types.common(left.type, right.type);
    _ = try ctx.irType(node, kind);
    const part = partType(ctx, kind);
    const builder = ctx.function.?.builder;
    const eql = std.mem.eql;

    if (eql(u8, text, "==") or eql(u8, text, "!=")) {
        const a = try convert(ctx, node, left, kind);
        const b = try convert(ctx, node, right, kind);
        var same: [2]*c.ig_value = undefined;
        for (&same, [_]bool{ false, true }) |*out, second| {
            const x = try read(ctx, node, a, second);
            const y = try read(ctx, node, b, second);
            out.* = try ctx.check(node, c.ig_fcmp(builder, c.IG_CMP_OEQ, x.value, y.value));
        }
        var bit = try ctx.check(node, c.ig_and(builder, same[0], same[1], 0));
        if (text[0] == '!') bit = try expression.invert(ctx, node, bit);
        const ty = try ctx.irType(node, types.int_type);
        return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_zext(builder, bit, ty)) };
    }
    if (text.len != 1 or std.mem.findScalar(u8, "+-*/", text[0]) == null) return ctx.fail(node, "invalid operands");

    // NOTE: a real operand stays one, so it does not add a zero imaginary part that would lose the sign of a
    // zero or make a NaN of an infinity.
    if (!is(ctx, left.type) or !is(ctx, right.type)) {
        const scalar_first = !is(ctx, left.type);
        const scalar = try expression.convert(ctx, node, if (scalar_first) left else right, part);
        const other = try convert(ctx, node, if (scalar_first) right else left, kind);
        const x = (try read(ctx, node, other, false)).value.?;
        const y = (try read(ctx, node, other, true)).value.?;
        const s = scalar.value.?;
        switch (text[0]) {
            '+' => return make(ctx, node, kind, try ctx.check(node, c.ig_fadd(builder, x, s, 0)), y),
            '-' => {
                if (!scalar_first) return make(ctx, node, kind, try ctx.check(node, c.ig_fsub(builder, x, s, 0)), y);
                const first = try ctx.check(node, c.ig_fsub(builder, s, x, 0));
                return make(ctx, node, kind, first, try ctx.check(node, c.ig_fneg(builder, y, 0)));
            },
            '*' => return make(
                ctx,
                node,
                kind,
                try ctx.check(node, c.ig_fmul(builder, x, s, 0)),
                try ctx.check(node, c.ig_fmul(builder, y, s, 0)),
            ),
            else => if (!scalar_first) return make(
                ctx,
                node,
                kind,
                try ctx.check(node, c.ig_fdiv(builder, x, s, 0)),
                try ctx.check(node, c.ig_fdiv(builder, y, s, 0)),
            ),
        }
    }

    const a = try convert(ctx, node, left, kind);
    const b = try convert(ctx, node, right, kind);
    if (text[0] == '+' or text[0] == '-') {
        var result: [2]*c.ig_value = undefined;
        for (&result, [_]bool{ false, true }) |*out, second| {
            const x = (try read(ctx, node, a, second)).value;
            const y = (try read(ctx, node, b, second)).value;
            out.* = try ctx.check(node, if (text[0] == '+') c.ig_fadd(builder, x, y, 0) else c.ig_fsub(builder, x, y, 0));
        }
        return make(ctx, node, kind, result[0], result[1]);
    }
    // NOTE: libgcc recovers the infinities that the textbook formulas turn into NaNs.
    const name: [*:0]const u8 = if (part == types.float_type)
        (if (text[0] == '*') "__mulsc3" else "__divsc3")
    else
        (if (text[0] == '*') "__muldc3" else "__divdc3");
    var arguments = [_]?*c.ig_value{
        (try read(ctx, node, a, false)).value,
        (try read(ctx, node, a, true)).value,
        (try read(ctx, node, b, false)).value,
        (try read(ctx, node, b, true)).value,
    };
    const pointer = c.ig_type_ptr(ctx.context);
    const made = try ctx.check(node, c.ig_call_symbol(builder, name, pointer, &arguments, arguments.len, c.IG_CC_C));
    try ctx.succeed(node, c.ig_call_set_result_struct(builder, made, try record.layout(ctx, node, kind)));
    return .{ .type = kind, .value = made };
}

pub fn unary(ctx: *Context, node: u32, text: []const u8, value: Value) Error!Value {
    if (std.mem.eql(u8, text, "+")) return value;
    const negates_real = std.mem.eql(u8, text, "-");
    if (!negates_real and !std.mem.eql(u8, text, "~")) return ctx.fail(node, "invalid operand");
    const builder = ctx.function.?.builder;
    var first = (try read(ctx, node, value, false)).value.?;
    if (negates_real) first = try ctx.check(node, c.ig_fneg(builder, first, 0));
    const second = (try read(ctx, node, value, true)).value;
    return make(ctx, node, value.type, first, try ctx.check(node, c.ig_fneg(builder, second, 0)));
}

pub const Accessor = struct { part: types.Id, operation: enum { real, imaginary, conjugate } };

// NOTE: the builtin forms of `creal`, `cimag` and `conj`, whose names end in `f` for floats.
pub fn accessor(name: []const u8) ?Accessor {
    const single = std.mem.endsWith(u8, name, "f");
    const stem = if (single) name[0 .. name.len - 1] else name;
    const part = if (single) types.float_type else types.double_type;
    if (std.mem.eql(u8, stem, "creal")) return .{ .part = part, .operation = .real };
    if (std.mem.eql(u8, stem, "cimag")) return .{ .part = part, .operation = .imaginary };
    if (std.mem.eql(u8, stem, "conj")) return .{ .part = part, .operation = .conjugate };
    return null;
}

pub fn apply(ctx: *Context, node: u32, found: Accessor, arguments: []const u32) Error!Value {
    if (arguments.len != 1) return ctx.fail(node, "wrong number of arguments");
    const value = try convert(ctx, node, try expression.rvalue(ctx, arguments[0]), of(found.part));
    return switch (found.operation) {
        .real => read(ctx, node, value, false),
        .imaginary => read(ctx, node, value, true),
        .conjugate => unary(ctx, node, "~", value),
    };
}

// NOTE: `__builtin_complex`, which keeps the parts as they are where arithmetic with `I` would not.
pub fn build(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    if (arguments.len != 2) return ctx.fail(node, "wrong number of arguments");
    const first = try expression.rvalue(ctx, arguments[0]);
    const second = try expression.rvalue(ctx, arguments[1]);
    const part = ctx.types.plain(first.type);
    if ((part != types.float_type and part != types.double_type) or ctx.types.plain(second.type) != part) {
        return ctx.fail(node, "__builtin_complex takes two floats or two doubles");
    }
    return make(ctx, node, of(part), first.value.?, second.value.?);
}

// NOTE: a constant, whose `second` is null while nothing imaginary has entered it.
const Constant = struct {
    part: types.Id,
    first: f64,
    second: ?f64 = null,
};

pub fn initializer(ctx: *Context, node: u32, kind: types.Id) Error![2]f64 {
    _ = try ctx.irType(node, kind);
    const found = try evaluate(ctx, node);
    var parts = [2]f64{ found.first, found.second orelse 0 };
    if (ctx.types.get(kind).bits == 64) for (&parts) |*value| {
        value.* = @as(f32, @floatCast(value.*));
    };
    return parts;
}

fn widest(a: types.Id, b: types.Id) types.Id {
    return if (a == types.double_type or b == types.double_type) types.double_type else types.float_type;
}

fn scalarConstant(ctx: *Context, node: u32) Error!Constant {
    const found = try real.evaluate(ctx, node);
    const part = if (found.type == types.float_type) types.float_type else types.double_type;
    return .{ .part = part, .first = (try real.convert(ctx, node, found, types.double_type)).narrow };
}

fn evaluate(ctx: *Context, node: u32) Error!Constant {
    switch (ctx.tag(node)) {
        .number => {
            if (!literal.isImaginary(ctx.token(node).text)) return scalarConstant(ctx, node);
            const found = try literal.float(ctx, node);
            if (found.type == types.long_double) return ctx.fail(node, "_Complex long double is not supported yet");
            return .{ .part = found.type, .first = 0, .second = found.value };
        },
        .unary => {
            const text = ctx.token(node).text;
            var value = try evaluate(ctx, (try ctx.children(node))[0]);
            if (std.mem.eql(u8, text, "+")) return value;
            if (std.mem.eql(u8, text, "-")) value.first = -value.first;
            if (!std.mem.eql(u8, text, "-") and !std.mem.eql(u8, text, "~")) {
                return ctx.fail(node, "not a constant expression");
            }
            if (value.second) |second| value.second = -second;
            return value;
        },
        .binary => return combine(ctx, node),
        .cast => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            var value = try evaluate(ctx, parts[1]);
            if (is(ctx, kind)) {
                value.part = partType(ctx, kind);
                value.second = value.second orelse 0;
                return value;
            }
            const number = real.Number{ .type = types.double_type, .narrow = value.first };
            const converted = try real.convert(ctx, node, number, kind);
            if (!ctx.types.isFloating(kind)) return ctx.fail(node, "not a constant expression");
            return .{ .part = if (kind == types.float_type) kind else types.double_type, .first = converted.narrow };
        },
        .generic => return evaluate(ctx, try expression.generic(ctx, node)),
        .call => {
            if (try constant.chosenExpression(ctx, node)) |chosen| return evaluate(ctx, chosen);
            const parts = try ctx.children(node);
            const named = ctx.tag(parts[0]) == .identifier and
                std.mem.eql(u8, ctx.token(parts[0]).text, "__builtin_complex");
            if (!named or parts.len != 3) return scalarConstant(ctx, node);
            const first = try scalarConstant(ctx, parts[1]);
            const second = try scalarConstant(ctx, parts[2]);
            return .{ .part = widest(first.part, second.part), .first = first.first, .second = second.first };
        },
        else => return scalarConstant(ctx, node),
    }
}

fn combine(ctx: *Context, node: u32) Error!Constant {
    const parts = try ctx.children(node);
    const text = ctx.token(node).text;
    const a = try evaluate(ctx, parts[0]);
    const b = try evaluate(ctx, parts[1]);
    if (text.len != 1) return ctx.fail(node, "not a constant expression");
    var result = Constant{ .part = widest(a.part, b.part), .first = 0 };
    const x = a.second orelse 0;
    const y = b.second orelse 0;
    const complex = a.second != null or b.second != null;
    switch (text[0]) {
        '+' => {
            result.first = a.first + b.first;
            if (complex) result.second = if (a.second == null) y else if (b.second == null) x else x + y;
        },
        '-' => {
            result.first = a.first - b.first;
            if (complex) result.second = if (a.second == null) -y else if (b.second == null) x else x - y;
        },
        '*' => if (a.second != null and b.second != null) {
            result.first = a.first * b.first - x * y;
            result.second = a.first * y + x * b.first;
        } else {
            result.first = a.first * b.first;
            if (complex) result.second = if (a.second == null) a.first * y else x * b.first;
        },
        '/' => if (b.second != null) {
            const scale = b.first * b.first + y * y;
            result.first = (a.first * b.first + x * y) / scale;
            result.second = (x * b.first - a.first * y) / scale;
        } else {
            result.first = a.first / b.first;
            if (complex) result.second = x / b.first;
        },
        else => return ctx.fail(node, "not a constant expression"),
    }
    return result;
}
