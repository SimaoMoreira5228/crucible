const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const control = @import("control.zig");
const constant = @import("constant.zig");
const expression = @import("expression.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

pub fn is(ctx: *const Context, kind: types.Id) bool {
    return ctx.types.get(kind).kind == .vector;
}

// NOTE: the type `__attribute__((vector_size(bytes)))` makes of the element type `kind`.
pub fn declare(ctx: *Context, node: u32, kind: types.Id, bytes: u32) Error!types.Id {
    const element = ctx.types.get(kind);
    const plain = ctx.types.plain(kind);
    const usable = (element.kind == .integer and element.bits <= 64) or
        (element.kind == .floating and element.bits <= 64);
    if (!usable) return ctx.fail(node, "a vector holds integers or floating point numbers");
    const width = element.bits / 8;
    if (bytes < width or !std.math.isPowerOfTwo(bytes) or bytes % width != 0) {
        return ctx.fail(node, "a vector size must be a power of two multiple of its element");
    }
    const made = try ctx.types.add(ctx.arena, .{ .kind = .vector, .child = plain, .count = bytes / width });
    return ctx.types.qualified(ctx.arena, made, element.qualifiers);
}

pub fn irType(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_type {
    const found = ctx.types.get(kind);
    const size = ctx.types.size(kind).?;
    if (size != 8 and size != 16 and size != 32) {
        return ctx.fail(node, "only vectors of 8, 16 or 32 bytes can be computed with yet");
    }
    const element = try ctx.irType(node, found.child);
    return ctx.check(node, c.ig_type_vector(ctx.context, @intCast(found.count.?), element, 0));
}

fn splat(ctx: *Context, node: u32, kind: types.Id, scalar: *c.ig_value) Error!*c.ig_value {
    return ctx.check(node, c.ig_splat(ctx.function.?.builder, scalar, try irType(ctx, node, kind)));
}

fn filled(ctx: *Context, node: u32, kind: types.Id, number: i64) Error!*c.ig_value {
    const element = ctx.types.get(kind).child;
    const ty = try ctx.irType(node, element);
    const builder = ctx.function.?.builder;
    const scalar = if (ctx.types.isFloating(element))
        c.ig_const_float(builder, ty, 0)
    else
        c.ig_const_int(builder, ty, number);
    return splat(ctx, node, kind, try ctx.check(node, scalar));
}

pub fn zero(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_value {
    return filled(ctx, node, kind, 0);
}

// NOTE: a cast between a vector and another value of its size keeps the bytes.
pub fn convert(ctx: *Context, node: u32, from: Value, to: types.Id) Error!Value {
    const value = from.value orelse return ctx.fail(node, "a void value is used");
    const source = ctx.types.get(from.type);
    const target = ctx.types.get(to);
    const reinterpretable = (source.kind == .vector or source.kind == .integer) and
        (target.kind == .vector or target.kind == .integer);
    const size = ctx.types.size(to).?;
    if (!reinterpretable or ctx.types.size(from.type).? != size) {
        return ctx.fail(node, "a vector converts only to a vector or integer of the same size");
    }
    const from_type = try ctx.irType(node, from.type);
    const to_type = try ctx.irType(node, to);
    if (from_type == to_type) return .{ .type = to, .value = value };

    const builder = ctx.function.?.builder;
    if (source.kind == .vector and target.kind == .vector) {
        return .{ .type = to, .value = try ctx.check(node, c.ig_bitcast(builder, value, to_type)) };
    }
    const address = try control.allocate(ctx, node, size, @intCast(size));
    _ = try ctx.check(node, c.ig_store(builder, address, value, 0, 0));
    return .{ .type = to, .value = try ctx.check(node, c.ig_load(builder, to_type, address, 0, 0)) };
}

// NOTE: a scalar beside a vector stands for a vector holding it in every lane.
fn widen(ctx: *Context, node: u32, operand: Value, kind: types.Id) Error!*c.ig_value {
    if (is(ctx, operand.type)) {
        const found = ctx.types.get(operand.type);
        const wanted = ctx.types.get(kind);
        const element = ctx.types.get(found.child);
        const expected = ctx.types.get(wanted.child);
        if (found.count.? != wanted.count.? or element.kind != expected.kind or element.bits != expected.bits) {
            return ctx.fail(node, "the vectors differ in shape; a cast is needed");
        }
        return operand.value orelse ctx.fail(node, "a void value is used");
    }
    if (!ctx.types.isArithmetic(operand.type)) return ctx.fail(node, "invalid operands");
    const element = ctx.types.get(kind).child;
    if (ctx.types.isFloating(operand.type) and !ctx.types.isFloating(element)) {
        return ctx.fail(node, "a floating operand does not fit an integer vector");
    }
    const scalar = try expression.convert(ctx, node, operand, element);
    return splat(ctx, node, kind, scalar.value.?);
}

pub fn binary(ctx: *Context, node: u32, text: []const u8, left: Value, right: Value) Error!Value {
    const kind = ctx.types.plain(if (is(ctx, left.type)) left.type else right.type);
    const shape = ctx.types.get(kind);
    const element = ctx.types.get(shape.child);
    const x = try widen(ctx, node, left, kind);
    const eql = std.mem.eql;
    const shifting = eql(u8, text, "<<") or eql(u8, text, ">>");
    // NOTE: a shift count may be a vector of another signedness.
    const y = if (shifting and is(ctx, right.type))
        (try convert(ctx, node, right, kind)).value.?
    else
        try widen(ctx, node, right, kind);
    const builder = ctx.function.?.builder;
    const floating = element.kind == .floating;

    if (comparison(text, floating, element.signed)) |predicate| {
        const mask = try maskType(ctx, node, kind);
        var bit = try ctx.check(node, if (floating)
            c.ig_fcmp(builder, @intCast(predicate), x, y)
        else
            c.ig_icmp(builder, @intCast(predicate), x, y));
        if (!floating or !eql(u8, text, "!=")) {
            return .{ .type = mask, .value = try ctx.check(node, c.ig_sext(builder, bit, try irType(ctx, node, mask))) };
        }
        const ones = try filled(ctx, node, mask, -1);
        const zeros = try filled(ctx, node, mask, 0);
        // NOTE: a floating `!=` is true for a NaN, so it is the ordered equality with the arms swapped.
        const picked = try ctx.check(node, c.ig_select(builder, bit, zeros, ones));
        bit = picked;
        return .{ .type = mask, .value = bit };
    }

    const result = if (floating) blk: {
        if (eql(u8, text, "+")) break :blk c.ig_fadd(builder, x, y, 0);
        if (eql(u8, text, "-")) break :blk c.ig_fsub(builder, x, y, 0);
        if (eql(u8, text, "*")) break :blk c.ig_fmul(builder, x, y, 0);
        if (eql(u8, text, "/")) break :blk c.ig_fdiv(builder, x, y, 0);
        return ctx.fail(node, "invalid operands");
    } else if (eql(u8, text, "<<"))
        c.ig_shl(builder, x, y, 0)
    else if (eql(u8, text, ">>"))
        (if (element.signed) c.ig_ashr(builder, x, y, 0) else c.ig_lshr(builder, x, y, 0))
    else switch (text[0]) {
        '+' => c.ig_add(builder, x, y, 0),
        '-' => c.ig_sub(builder, x, y, 0),
        '*' => c.ig_mul(builder, x, y, 0),
        '/' => if (element.signed) c.ig_sdiv(builder, x, y, 0) else c.ig_udiv(builder, x, y, 0),
        '%' => if (element.signed) c.ig_srem(builder, x, y, 0) else c.ig_urem(builder, x, y, 0),
        '&' => c.ig_and(builder, x, y, 0),
        '|' => c.ig_or(builder, x, y, 0),
        '^' => c.ig_xor(builder, x, y, 0),
        else => return ctx.fail(node, "unsupported operator"),
    };
    return .{ .type = kind, .value = try ctx.check(node, result) };
}

pub fn unary(ctx: *Context, node: u32, text: []const u8, operand: Value) Error!Value {
    const kind = ctx.types.plain(operand.type);
    const element = ctx.types.get(ctx.types.get(kind).child);
    const builder = ctx.function.?.builder;
    const eql = std.mem.eql;
    if (eql(u8, text, "+")) return operand;
    if (eql(u8, text, "-")) {
        const value = operand.value orelse return ctx.fail(node, "a void value is used");
        const result = if (element.kind == .floating)
            c.ig_fneg(builder, value, 0)
        else
            c.ig_sub(builder, try zero(ctx, node, kind), value, 0);
        return .{ .type = kind, .value = try ctx.check(node, result) };
    }
    if (eql(u8, text, "~") and element.kind == .integer) {
        const value = operand.value orelse return ctx.fail(node, "a void value is used");
        return .{ .type = kind, .value = try ctx.check(node, c.ig_xor(builder, value, try filled(ctx, node, kind, -1), 0)) };
    }
    return ctx.fail(node, "invalid operand");
}

// NOTE: a comparison gives -1 or 0 in a signed lane as wide as the ones compared.
fn maskType(ctx: *Context, node: u32, kind: types.Id) Error!types.Id {
    const shape = ctx.types.get(kind);
    const element: types.Id = switch (ctx.types.get(shape.child).bits) {
        8 => types.signed_char,
        16 => types.short_type,
        32 => types.int_type,
        64 => types.long_type,
        else => return ctx.fail(node, "unsupported vector element"),
    };
    return ctx.types.add(ctx.arena, .{ .kind = .vector, .child = element, .count = shape.count });
}

fn comparison(text: []const u8, floating: bool, signed: bool) ?c_int {
    const names = [_][]const u8{ "==", "!=", "<", "<=", ">", ">=" };
    const ordered = [_]c_int{ c.IG_CMP_OEQ, c.IG_CMP_OEQ, c.IG_CMP_OLT, c.IG_CMP_OLE, c.IG_CMP_OGT, c.IG_CMP_OGE };
    const signed_of = [_]c_int{ c.IG_CMP_EQ, c.IG_CMP_NE, c.IG_CMP_SLT, c.IG_CMP_SLE, c.IG_CMP_SGT, c.IG_CMP_SGE };
    const unsigned_of = [_]c_int{ c.IG_CMP_EQ, c.IG_CMP_NE, c.IG_CMP_ULT, c.IG_CMP_ULE, c.IG_CMP_UGT, c.IG_CMP_UGE };
    for (names, 0..) |name, index| {
        if (!std.mem.eql(u8, text, name)) continue;
        if (floating) return ordered[index];
        return if (signed) signed_of[index] else unsigned_of[index];
    }
    return null;
}

pub fn shuffle(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    if (arguments.len < 3) return ctx.fail(node, "wrong number of arguments");
    const first = try expression.rvalue(ctx, arguments[0]);
    const second = try expression.rvalue(ctx, arguments[1]);
    if (!is(ctx, first.type) or !is(ctx, second.type)) return ctx.fail(node, "only vectors can be shuffled");
    const kind = ctx.types.plain(first.type);
    const source = ctx.types.get(kind);
    const right = try widen(ctx, node, second, kind);

    const indices = arguments[2..];
    const mask = try ctx.arena.alloc(u32, indices.len);
    for (indices, mask) |argument, *out| {
        const found = try constant.evaluate(ctx, argument);
        if (found.value < -1 or found.value >= 2 * source.count.?) {
            return ctx.fail(node, "a shuffle index is out of range");
        }
        out.* = @intCast(@max(found.value, 0));
    }
    const bytes = std.math.cast(u32, indices.len * ctx.types.size(source.child).?) orelse
        return ctx.fail(node, "too many shuffle indices");
    const result = try declare(ctx, node, source.child, bytes);
    const made = c.ig_shuffle(
        ctx.function.?.builder,
        first.value,
        right,
        try irType(ctx, node, result),
        mask.ptr,
        mask.len,
    );
    return .{ .type = result, .value = try ctx.check(node, made) };
}

// NOTE: a lane is reached through memory, so a vector that is not an object is first put in one.
// NOTE: GCC's `__builtin_shuffle`, whose mask is a value and picks modulo the elements it has to pick from. The
// sources go to memory, one after the other, so that each element can be read at an index found at run time.
pub fn shuffleByMask(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    if (arguments.len != 2 and arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const first = try expression.rvalue(ctx, arguments[0]);
    const second = if (arguments.len == 3) try expression.rvalue(ctx, arguments[1]) else null;
    const mask = try expression.rvalue(ctx, arguments[arguments.len - 1]);
    if (!is(ctx, first.type) or !is(ctx, mask.type)) return ctx.fail(node, "only vectors can be shuffled");
    const kind = ctx.types.plain(first.type);
    const source = ctx.types.get(kind);
    const picks = ctx.types.get(ctx.types.plain(mask.type));
    const count = source.count.?;
    const width = ctx.types.size(source.child).?;
    if (!ctx.types.isInteger(picks.child) or picks.count.? != count or ctx.types.size(picks.child).? != width) {
        return ctx.fail(node, "a shuffle mask holds one integer of the element's size for each element");
    }
    if (second) |other| {
        if (!ctx.types.same(ctx.types.plain(other.type), kind)) return ctx.fail(node, "the shuffled vectors differ");
    }

    const builder = ctx.function.?.builder;
    const size = ctx.types.size(kind).?;
    const alignment: u32 = @intCast(size);
    const sources = try control.allocate(ctx, node, 2 * size, alignment);
    _ = try ctx.check(node, c.ig_store(builder, sources, first.value, 0, 0));
    if (second) |other| {
        const above = try expression.offset(ctx, node, sources, size);
        _ = try ctx.check(node, c.ig_store(builder, above, other.value, 0, 0));
    }
    const indices = try control.allocate(ctx, node, size, alignment);
    _ = try ctx.check(node, c.ig_store(builder, indices, mask.value, 0, 0));
    const result = try control.allocate(ctx, node, size, alignment);

    const element = try ctx.irType(node, source.child);
    const picked = try ctx.irType(node, picks.child);
    const long = try ctx.irType(node, types.unsigned_long);
    const limit = if (second == null) count else 2 * count;
    const modulo = try ctx.check(node, c.ig_const_int(builder, long, @intCast(limit - 1)));
    const step = try ctx.check(node, c.ig_const_int(builder, long, @intCast(width)));
    for (0..count) |index| {
        const at = try expression.offset(ctx, node, indices, index * width);
        const read = try ctx.check(node, c.ig_load(builder, picked, at, 0, 0));
        const pick = try expression.convert(ctx, node, .{ .type = picks.child, .value = read }, types.unsigned_long);
        const wrapped = try ctx.check(node, c.ig_and(builder, pick.value, modulo, 0));
        const bytes = try ctx.check(node, c.ig_mul(builder, wrapped, step, 0));
        const from = try ctx.check(node, c.ig_ptradd(builder, sources, bytes, 0));
        const value = try ctx.check(node, c.ig_load(builder, element, from, 0, 0));
        const to = try expression.offset(ctx, node, result, index * width);
        _ = try ctx.check(node, c.ig_store(builder, to, value, 0, 0));
    }
    const whole = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_load(builder, whole, result, 0, 0)) };
}

pub fn lane(ctx: *Context, node: u32, vector: Value) Error!Value {
    const found = ctx.types.get(vector.type);
    var address = vector.object_address;
    if (address == null) {
        const size = ctx.types.size(vector.type).?;
        const made = try control.allocate(ctx, node, size, @intCast(size));
        _ = try ctx.check(node, c.ig_store(ctx.function.?.builder, made, vector.value, 0, 0));
        address = made;
    }
    const element = try ctx.types.qualified(ctx.arena, found.child, vector.object_qualifiers);
    return .{ .type = try ctx.types.pointer(ctx.arena, element), .value = address, .bound = found.count };
}
