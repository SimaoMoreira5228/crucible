const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const atomic = @import("atomic.zig");
const variable_array = @import("variable_array.zig");
const control = @import("control.zig");
const conversion = @import("convert.zig");
const vector = @import("vector.zig");
const complex = @import("complex.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

pub fn apply(ctx: *Context, node: u32, text: []const u8, left: Value, right: Value) Error!Value {
    const a = ctx.types.get(left.type);
    const b = ctx.types.get(right.type);
    if (a.kind == .vector or b.kind == .vector) return vector.binary(ctx, node, text, left, right);
    if (a.kind == .complex or b.kind == .complex) return complex.binary(ctx, node, text, left, right);
    if (a.kind == .pointer or b.kind == .pointer) return pointerOperator(ctx, node, text, left, right);
    if (ctx.types.isFloating(left.type) or ctx.types.isFloating(right.type)) return floatingOperator(ctx, node, text, left, right);
    if (!ctx.types.isInteger(left.type) or !ctx.types.isInteger(right.type)) return ctx.fail(node, "invalid operands");

    const eql = std.mem.eql;
    const shifting = eql(u8, text, "<<") or eql(u8, text, ">>");
    const kind = if (shifting) ctx.types.promote(left.type) else ctx.types.common(left.type, right.type);
    const x = (try expression.convert(ctx, node, left, kind)).value;
    const y = (try expression.convert(ctx, node, right, kind)).value;
    const signed = ctx.types.get(kind).signed;
    if (comparison(text, signed)) |predicate| return compare(ctx, node, predicate, x.?, y.?);

    const builder = ctx.function.?.builder;
    // NOTE: signed overflow is undefined in C, which the optimizer may use unless -fwrapv asks otherwise.
    const wrap: u32 = if (signed and !ctx.wrap_signed) c.IG_FLAG_NSW else 0;
    const overflow_trap: u16 = context.trap_overflow;
    const result = if (eql(u8, text, "<<"))
        c.ig_shl(builder, x, y, 0)
    else if (eql(u8, text, ">>"))
        (if (signed) c.ig_ashr(builder, x, y, 0) else c.ig_lshr(builder, x, y, 0))
    else if (ctx.check_overflow and (eql(u8, text, "+") or eql(u8, text, "-") or eql(u8, text, "*"))) blk: {
        const operation = text[0];
        const trap = if (operation == '+')
            (if (signed) c.ig_add_trap_s(builder, x, y, overflow_trap) else c.ig_add_trap_u(builder, x, y, overflow_trap))
        else if (operation == '-')
            (if (signed) c.ig_sub_trap_s(builder, x, y, overflow_trap) else c.ig_sub_trap_u(builder, x, y, overflow_trap))
        else
            (if (signed) c.ig_mul_trap_s(builder, x, y, overflow_trap) else c.ig_mul_trap_u(builder, x, y, overflow_trap));
        break :blk trap;
    } else switch (text[0]) {
        '+' => c.ig_add(builder, x, y, wrap),
        '-' => c.ig_sub(builder, x, y, wrap),
        '*' => c.ig_mul(builder, x, y, wrap),
        '/' => if (signed) c.ig_sdiv(builder, x, y, 0) else c.ig_udiv(builder, x, y, 0),
        '%' => if (signed) c.ig_srem(builder, x, y, 0) else c.ig_urem(builder, x, y, 0),
        '&' => c.ig_and(builder, x, y, 0),
        '|' => c.ig_or(builder, x, y, 0),
        '^' => c.ig_xor(builder, x, y, 0),
        else => return ctx.fail(node, "unsupported operator"),
    };
    return .{ .type = kind, .value = try ctx.check(node, result) };
}

fn floatingOperator(ctx: *Context, node: u32, text: []const u8, left: Value, right: Value) Error!Value {
    if (!ctx.types.isArithmetic(left.type) or !ctx.types.isArithmetic(right.type)) return ctx.fail(node, "invalid operands");
    const kind = ctx.types.common(left.type, right.type);
    const x = (try expression.convert(ctx, node, left, kind)).value;
    const y = (try expression.convert(ctx, node, right, kind)).value;
    const builder = ctx.function.?.builder;

    const eql = std.mem.eql;
    const predicates = [_]struct { []const u8, c_int }{
        .{ "==", c.IG_CMP_OEQ }, .{ "!=", c.IG_CMP_OEQ }, .{ "<", c.IG_CMP_OLT },
        .{ "<=", c.IG_CMP_OLE }, .{ ">", c.IG_CMP_OGT },  .{ ">=", c.IG_CMP_OGE },
    };
    for (predicates) |entry| {
        if (!eql(u8, text, entry[0])) continue;
        var bit = try ctx.check(node, c.ig_fcmp(builder, @intCast(entry[1]), x, y));
        // NOTE: `!=` is true for a NaN.
        if (eql(u8, text, "!=")) bit = try conversion.invert(ctx, node, bit);
        const ty = try ctx.irType(node, types.int_type);
        return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_zext(builder, bit, ty)) };
    }
    const result = if (eql(u8, text, "+"))
        c.ig_fadd(builder, x, y, 0)
    else if (eql(u8, text, "-"))
        c.ig_fsub(builder, x, y, 0)
    else if (eql(u8, text, "*"))
        c.ig_fmul(builder, x, y, 0)
    else if (eql(u8, text, "/"))
        c.ig_fdiv(builder, x, y, 0)
    else
        return ctx.fail(node, "invalid operands");
    return .{ .type = kind, .value = try ctx.check(node, result) };
}

fn comparison(text: []const u8, signed: bool) ?c_int {
    const eql = std.mem.eql;
    if (eql(u8, text, "==")) return c.IG_CMP_EQ;
    if (eql(u8, text, "!=")) return c.IG_CMP_NE;
    if (eql(u8, text, "<")) return if (signed) c.IG_CMP_SLT else c.IG_CMP_ULT;
    if (eql(u8, text, "<=")) return if (signed) c.IG_CMP_SLE else c.IG_CMP_ULE;
    if (eql(u8, text, ">")) return if (signed) c.IG_CMP_SGT else c.IG_CMP_UGT;
    if (eql(u8, text, ">=")) return if (signed) c.IG_CMP_SGE else c.IG_CMP_UGE;
    return null;
}

fn compare(ctx: *Context, node: u32, predicate: c_int, x: *c.ig_value, y: *c.ig_value) Error!Value {
    const builder = ctx.function.?.builder;
    const bit = try ctx.check(node, c.ig_icmp(builder, @intCast(predicate), x, y));
    const ty = try ctx.irType(node, types.int_type);
    return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_zext(builder, bit, ty)) };
}

fn elementSize(ctx: *Context, node: u32, pointer: types.Id) Error!*c.ig_value {
    return variable_array.size(ctx, node, ctx.types.get(pointer).child);
}

fn pointerOperator(ctx: *Context, node: u32, text: []const u8, left: Value, right: Value) Error!Value {
    const builder = ctx.function.?.builder;
    const a = ctx.types.get(left.type);
    const b = ctx.types.get(right.type);
    if (comparison(text, false)) |predicate| {
        const kind = if (a.kind == .pointer) left.type else right.type;
        const x = try expression.convert(ctx, node, left, kind);
        const y = try expression.convert(ctx, node, right, kind);
        return compare(ctx, node, predicate, x.value.?, y.value.?);
    }

    const subtracting = std.mem.eql(u8, text, "-");
    if (!subtracting and !std.mem.eql(u8, text, "+")) return ctx.fail(node, "invalid operands");
    if (a.kind == .pointer and b.kind == .pointer) {
        if (!subtracting) return ctx.fail(node, "invalid operands");
        const x = try expression.convert(ctx, node, left, types.long_type);
        const y = try expression.convert(ctx, node, right, types.long_type);
        const difference = try ctx.check(node, c.ig_sub(builder, x.value, y.value, 0));
        const size = try elementSize(ctx, node, left.type);
        // NOTE: both pointers are into one array, so its elements divide the difference.
        return .{ .type = types.long_type, .value = try ctx.check(node, c.ig_sdiv(builder, difference, size, c.IG_FLAG_EXACT)) };
    }

    const pointer = if (a.kind == .pointer) left else right;
    const count = if (a.kind == .pointer) right else left;
    if (!ctx.types.isInteger(count.type) or (subtracting and a.kind != .pointer)) return ctx.fail(node, "invalid operands");
    var amount = (try expression.convert(ctx, node, count, types.long_type)).value.?;
    amount = try ctx.check(node, c.ig_mul(builder, amount, try elementSize(ctx, node, pointer.type), 0));
    if (subtracting) {
        const zero = try expression.integer(ctx, node, types.long_type, 0);
        amount = try ctx.check(node, c.ig_sub(builder, zero.value, amount, 0));
    }
    const pointer_type = ctx.types.get(pointer.type);
    const result = if (pointer_type.gc_ref)
        c.ig_ref_derive(builder, pointer.value, amount)
    else
        c.ig_ptradd(builder, pointer.value, amount, 0);
    return .{ .type = pointer.type, .value = try ctx.check(node, result) };
}

pub fn binary(ctx: *Context, node: u32) Error!Value {
    const parts = try ctx.children(node);
    const text = ctx.token(node).text;
    if (std.mem.eql(u8, text, "&&") or std.mem.eql(u8, text, "||")) return control.shortCircuit(ctx, node, parts);
    const left = try expression.rvalue(ctx, parts[0]);
    return apply(ctx, node, text, left, try expression.rvalue(ctx, parts[1]));
}

pub fn assignment(ctx: *Context, node: u32) Error!Value {
    const parts = try ctx.children(node);
    const text = ctx.token(node).text;
    const place = try expression.lvalue(ctx, parts[0]);
    const right = try expression.rvalue(ctx, parts[1]);
    if (std.mem.eql(u8, text, "=")) return expression.write(ctx, node, place, right);
    if (ctx.types.get(place.type).atomic) |plain| {
        if (place.target == .address) return (try atomic.assign(ctx, node, place, plain, text[0 .. text.len - 1], right)).new;
    }

    const current = try expression.read(ctx, node, place);
    return expression.write(ctx, node, place, try apply(ctx, node, text[0 .. text.len - 1], current, right));
}

pub fn step(ctx: *Context, node: u32, operand: u32, after: bool) Error!Value {
    const place = try expression.lvalue(ctx, operand);
    const one = try expression.integer(ctx, node, types.int_type, 1);
    const text = ctx.token(node).text[0..1];
    if (ctx.types.get(place.type).atomic) |plain| {
        if (place.target == .address) {
            const updated = try atomic.assign(ctx, node, place, plain, text, one);
            return if (after) updated.old else updated.new;
        }
    }
    const old = try expression.read(ctx, node, place);
    const new = try expression.write(ctx, node, place, try apply(ctx, node, text, old, one));
    return if (after) old else new;
}

pub fn unary(ctx: *Context, node: u32) Error!Value {
    const operand = (try ctx.children(node))[0];
    const text = ctx.token(node).text;
    const eql = std.mem.eql;
    if (eql(u8, text, "++") or eql(u8, text, "--")) return step(ctx, node, operand, false);
    if (eql(u8, text, "*")) return expression.read(ctx, node, try expression.lvalue(ctx, node));
    if (eql(u8, text, "&")) {
        if (ctx.tag(operand) == .identifier) {
            if (ctx.symbols.get(ctx.token(operand).id)) |symbol| {
                if (symbol.storage == .function) return expression.rvalue(ctx, operand);
            }
        }
        const place = try expression.lvalue(ctx, operand);
        if (place.target != .address) return ctx.fail(node, "internal error: the address of an SSA variable");
        return .{ .type = try ctx.types.pointer(ctx.arena, place.type), .value = place.target.address };
    }

    const value = try expression.rvalue(ctx, operand);
    const half = std.mem.trim(u8, text, "_");
    if (eql(u8, half, "real") or eql(u8, half, "imag")) {
        const second = half[0] == 'i';
        if (complex.is(ctx, value.type)) return complex.read(ctx, node, value, second);
        if (!ctx.types.isArithmetic(value.type)) return ctx.fail(node, "invalid operand");
        if (!second) return value;
        const zero = try expression.integer(ctx, node, types.int_type, 0);
        return expression.convert(ctx, node, zero, value.type);
    }
    if (eql(u8, text, "!")) {
        const set = try expression.truth(ctx, node, value);
        const builder = ctx.function.?.builder;
        const zero = try ctx.check(node, c.ig_const_int(builder, c.ig_type_int(ctx.context, 1), 0));
        return compare(ctx, node, c.IG_CMP_EQ, set, zero);
    }
    if (vector.is(ctx, value.type)) return vector.unary(ctx, node, text, value);
    if (complex.is(ctx, value.type)) return complex.unary(ctx, node, text, value);
    if (ctx.types.isFloating(value.type)) {
        if (eql(u8, text, "+")) return value;
        if (!eql(u8, text, "-")) return ctx.fail(node, "invalid operand");
        return .{ .type = value.type, .value = try ctx.check(node, c.ig_fneg(ctx.function.?.builder, value.value, 0)) };
    }
    if (!ctx.types.isInteger(value.type)) return ctx.fail(node, "invalid operand");
    const kind = ctx.types.promote(value.type);
    if (eql(u8, text, "+")) return expression.convert(ctx, node, value, kind);
    if (eql(u8, text, "-")) {
        return apply(ctx, node, "-", try expression.integer(ctx, node, kind, 0), try expression.convert(ctx, node, value, kind));
    }
    if (eql(u8, text, "~")) {
        return apply(ctx, node, "^", try expression.convert(ctx, node, value, kind), try expression.integer(ctx, node, kind, -1));
    }
    return ctx.fail(node, "unsupported operator");
}

pub fn conditional(ctx: *Context, node: u32) Error!Value {
    const parts = try ctx.children(node);
    if (parts.len != 3) return ctx.fail(node, "an omitted middle operand is not supported yet");
    return control.select(ctx, node, parts);
}
