const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const vector = @import("vector.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

pub fn convert(ctx: *Context, node: u32, from: Value, to: types.Id) Error!Value {
    const target = ctx.types.get(to);
    if (target.kind == .void) return .{ .type = to };
    const value = from.value orelse return ctx.fail(node, "a void value is used");
    // NOTE: lowering either type reports that complex values are not supported.
    if (target.kind == .complex) _ = try ctx.irType(node, to);
    if (ctx.types.get(from.type).kind == .complex) _ = try ctx.irType(node, from.type);
    if (ctx.isRecord(to)) {
        if (!ctx.types.same(ctx.types.plain(from.type), ctx.types.plain(to))) {
            return ctx.fail(node, "incompatible struct or union");
        }
        return from;
    }
    const source = ctx.types.get(from.type);
    if (source.kind == .vector or target.kind == .vector) return vector.convert(ctx, node, from, to);
    if (!ctx.types.isScalar(to)) return ctx.fail(node, "unsupported conversion");

    const b = ctx.function.?.builder;
    if (target.kind == .boolean) {
        if (source.kind == .boolean) return .{ .type = to, .value = value };
        const set = try truth(ctx, node, from);
        return .{ .type = to, .value = try ctx.check(node, c.ig_zext(b, set, try ctx.irType(node, to))) };
    }
    const ty = try ctx.irType(node, to);
    if (source.kind == .floating or target.kind == .floating) {
        if (source.kind == .pointer or target.kind == .pointer) return ctx.fail(node, "unsupported conversion");
        const wide = ctx.isExtended(from.type) or ctx.isExtended(to);
        if (wide and (source.bits > 64 and source.kind != .floating or target.bits > 64 and target.kind != .floating)) {
            return ctx.fail(node, "a conversion between long double and __int128 is not supported yet");
        }
        if (source.kind == .floating and target.kind == .floating) {
            if (source.bits == target.bits) return .{ .type = to, .value = value };
            const result = if (source.bits > target.bits) c.ig_fptrunc(b, value, ty) else c.ig_fpext(b, value, ty);
            return .{ .type = to, .value = try ctx.check(node, result) };
        }
        const result = if (source.kind == .floating)
            (if (target.signed) c.ig_fptosi(b, value, ty) else c.ig_fptoui(b, value, ty))
        else
            (if (source.signed) c.ig_sitofp(b, value, ty) else c.ig_uitofp(b, value, ty));
        return .{ .type = to, .value = try ctx.check(node, result) };
    }
    if (source.kind == .pointer or target.kind == .pointer) {
        if (source.kind == .pointer and target.kind == .pointer) {
            if (source.gc_ref == target.gc_ref) return .{ .type = to, .value = value };
            if (ctx.function != null) try ctx.ensureGcStrategy(node);
            const converted = try ctx.irType(node, to);
            return .{ .type = to, .value = try ctx.check(node, c.ig_bitcast(b, value, converted)) };
        }
        if (source.kind == .pointer and source.gc_ref and ctx.function != null) {
            try ctx.ensureGcStrategy(node);
        }
        // NOTE: pointers and integers meet at 64 bits.
        var wide = value;
        if (source.kind != .pointer and source.bits < 64) {
            const long = try ctx.irType(node, types.long_type);
            wide = try ctx.check(node, if (source.signed) c.ig_sext(b, value, long) else c.ig_zext(b, value, long));
        }
        if (target.kind == .pointer) return .{ .type = to, .value = try ctx.check(node, c.ig_bitcast(b, wide, ty)) };
        const long = try ctx.irType(node, types.long_type);
        const bits = try ctx.check(node, c.ig_bitcast(b, wide, long));
        if (target.bits == 64) return .{ .type = to, .value = bits };
        return .{ .type = to, .value = try ctx.check(node, c.ig_trunc(b, bits, ty)) };
    }
    if (source.bits == target.bits) return .{ .type = to, .value = value };
    const result = if (source.bits > target.bits)
        c.ig_trunc(b, value, ty)
    else if (source.signed)
        c.ig_sext(b, value, ty)
    else
        c.ig_zext(b, value, ty);
    return .{ .type = to, .value = try ctx.check(node, result) };
}

pub fn truth(ctx: *Context, node: u32, from: Value) Error!*c.ig_value {
    const value = from.value orelse return ctx.fail(node, "a void value is used as a condition");
    const b = ctx.function.?.builder;
    const ty = try ctx.irType(node, from.type);
    const kind = ctx.types.get(from.type).kind;
    if (kind == .vector) return ctx.fail(node, "a vector cannot be used as a condition");
    if (kind == .floating) {
        // NOTE: a NaN is not zero, so the ordered equality is what gets inverted.
        const zero = try ctx.floatingZero(node, from.type);
        const equal = try ctx.check(node, c.ig_fcmp(b, c.IG_CMP_OEQ, value, zero));
        return invert(ctx, node, equal);
    }
    const zero = try ctx.check(node, if (kind == .pointer) c.ig_const_null(b, ty) else c.ig_const_int(b, ty, 0));
    return ctx.check(node, c.ig_icmp(b, c.IG_CMP_NE, value, zero));
}

pub fn invert(ctx: *Context, node: u32, bit: *c.ig_value) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const one = try ctx.check(node, c.ig_const_int(b, c.ig_type_int(ctx.context, 1), -1));
    return ctx.check(node, c.ig_xor(b, bit, one, 0));
}
