const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const convert = @import("convert.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

// NOTE: only the bytes the field touches are accessed, so neighbours are never written.
fn byteCount(bits: types.Bits) u8 {
    return @intCast((@as(u16, bits.shift) + bits.width + 7) / 8);
}

fn load(ctx: *Context, node: u32, address: *c.ig_value, count: u8, flags: u32) Error!*c.ig_value {
    const b = ctx.function.?.builder;
    const long = try ctx.irType(node, types.unsigned_long);
    var result: ?*c.ig_value = null;
    for (0..count) |index| {
        const byte_type = try ctx.irType(node, types.unsigned_char);
        const at = try expression.offset(ctx, node, address, index);
        const byte = try ctx.check(node, c.ig_load(b, byte_type, at, 1, flags));
        var wide = try ctx.check(node, c.ig_zext(b, byte, long));
        const amount = try ctx.check(node, c.ig_const_int(b, long, @intCast(index * 8)));
        wide = try ctx.check(node, c.ig_shl(b, wide, amount, 0));
        result = if (result) |so_far| try ctx.check(node, c.ig_or(b, so_far, wide, 0)) else wide;
    }
    return result.?;
}

// NOTE: the field's value in the low `width` bits of `raw`, extended as its type says.
fn extend(ctx: *Context, node: u32, kind: types.Id, bits: types.Bits, raw: *c.ig_value) Error!Value {
    const b = ctx.function.?.builder;
    const long = try ctx.irType(node, types.long_type);
    const signed = ctx.types.get(kind).signed;
    const amount = try ctx.check(node, c.ig_const_int(b, long, 64 - @as(i64, bits.width)));
    const high = try ctx.check(node, c.ig_shl(b, raw, amount, 0));
    const low = try ctx.check(node, if (signed) c.ig_ashr(b, high, amount, 0) else c.ig_lshr(b, high, amount, 0));
    // NOTE: a field narrower than `int` promotes to `int` whatever its signedness.
    var result = if (bits.width < 32) types.int_type else kind;
    // NOTE: as gcc has it, a field wider than `int` does its arithmetic at its own width.
    if (bits.width > 32 and bits.width < ctx.types.get(kind).bits) {
        result = try ctx.types.add(ctx.arena, .{ .kind = .integer, .bits = bits.width, .signed = signed });
    }
    return convert.convert(ctx, node, .{ .type = types.long_type, .value = low }, result);
}

pub fn read(ctx: *Context, node: u32, place: Place) Error!Value {
    const bits = place.bits.?;
    if (byteCount(bits) > 8) return ctx.fail(node, "this packed bit field is not supported yet");
    const b = ctx.function.?.builder;
    const flags: u32 = if (ctx.types.isVolatile(place.type)) c.IG_FLAG_VOLATILE else 0;
    var raw = try load(ctx, node, place.target.address, byteCount(bits), flags);
    const long = try ctx.irType(node, types.unsigned_long);
    const shift = try ctx.check(node, c.ig_const_int(b, long, bits.shift));
    raw = try ctx.check(node, c.ig_lshr(b, raw, shift, 0));
    return extend(ctx, node, place.type, bits, raw);
}

pub fn write(ctx: *Context, node: u32, place: Place, value: Value) Error!Value {
    const bits = place.bits.?;
    const count = byteCount(bits);
    if (count > 8) return ctx.fail(node, "this packed bit field is not supported yet");
    const b = ctx.function.?.builder;
    const flags: u32 = if (ctx.types.isVolatile(place.type)) c.IG_FLAG_VOLATILE else 0;
    const converted = try convert.convert(ctx, node, value, place.type);
    const long = try ctx.irType(node, types.unsigned_long);
    const wide = try convert.convert(ctx, node, converted, types.unsigned_long);

    const ones = if (bits.width >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits.width)) - 1;
    const mask = try ctx.check(node, c.ig_const_uint(b, long, ones << bits.shift));
    const shift = try ctx.check(node, c.ig_const_int(b, long, bits.shift));
    var placed = try ctx.check(node, c.ig_shl(b, wide.value, shift, 0));
    placed = try ctx.check(node, c.ig_and(b, placed, mask, 0));
    const old = try load(ctx, node, place.target.address, count, flags);
    const keep = try ctx.check(node, c.ig_const_uint(b, long, ~(ones << bits.shift)));
    const merged = try ctx.check(node, c.ig_or(b, try ctx.check(node, c.ig_and(b, old, keep, 0)), placed, 0));
    for (0..count) |index| {
        const amount = try ctx.check(node, c.ig_const_int(b, long, @intCast(index * 8)));
        const part = try ctx.check(node, c.ig_lshr(b, merged, amount, 0));
        const byte = try ctx.check(node, c.ig_trunc(b, part, try ctx.irType(node, types.unsigned_char)));
        _ = try ctx.check(node, c.ig_store(b, try expression.offset(ctx, node, place.target.address, index), byte, 1, flags));
    }
    return extend(ctx, node, place.type, bits, wide.value.?);
}
