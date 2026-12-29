const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const builtin = @import("builtin.zig");
const constant = @import("constant.zig");
const control = @import("control.zig");
const vector = @import("vector.zig");
const x86_shuffle = @import("x86_shuffle.zig");
const x86_sse = @import("x86_sse.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

const Operation = struct {
    name: []const u8,
    op: c_int,
    element: types.Id,
    bytes: u16,
    result: types.Id,
    result_bytes: u16,
};

fn operation(name: []const u8, op: c_int, element: types.Id, bytes: u16, result: types.Id, result_bytes: u16) Operation {
    return .{
        .name = name,
        .op = op,
        .element = element,
        .bytes = bytes,
        .result = result,
        .result_bytes = result_bytes,
    };
}

fn both(comptime stem: []const u8, op: c_int, element: types.Id, result: types.Id) [2]Operation {
    return .{
        operation(stem ++ "128", op, element, 16, result, 16),
        operation(stem ++ "256", op, element, 32, result, 32),
    };
}

// NOTE: gcc leaves the width off the 128 bit SSE floating point names.
fn floats(comptime stem: []const u8, op: c_int, element: types.Id, result: types.Id) [2]Operation {
    return .{
        operation(stem, op, element, 16, result, 16),
        operation(stem ++ "256", op, element, 32, result, 32),
    };
}

fn operations() []const Operation {
    const char = types.signed_char;
    const short = types.short_type;
    const int = types.int_type;
    const long = types.long_long;
    const single = types.float_type;
    const double = types.double_type;

    const entries = both("paddsb", c.IG_VECTOR_ADD_SAT_S, char, char) ++
        both("paddsw", c.IG_VECTOR_ADD_SAT_S, short, short) ++
        both("paddusb", c.IG_VECTOR_ADD_SAT_U, char, char) ++
        both("paddusw", c.IG_VECTOR_ADD_SAT_U, short, short) ++
        both("psubsb", c.IG_VECTOR_SUB_SAT_S, char, char) ++
        both("psubsw", c.IG_VECTOR_SUB_SAT_S, short, short) ++
        both("psubusb", c.IG_VECTOR_SUB_SAT_U, char, char) ++
        both("psubusw", c.IG_VECTOR_SUB_SAT_U, short, short) ++
        both("pminsb", c.IG_VECTOR_MIN_S, char, char) ++
        both("pminsw", c.IG_VECTOR_MIN_S, short, short) ++
        both("pminsd", c.IG_VECTOR_MIN_S, int, int) ++
        both("pminub", c.IG_VECTOR_MIN_U, char, char) ++
        both("pminuw", c.IG_VECTOR_MIN_U, short, short) ++
        both("pminud", c.IG_VECTOR_MIN_U, int, int) ++
        both("pmaxsb", c.IG_VECTOR_MAX_S, char, char) ++
        both("pmaxsw", c.IG_VECTOR_MAX_S, short, short) ++
        both("pmaxsd", c.IG_VECTOR_MAX_S, int, int) ++
        both("pmaxub", c.IG_VECTOR_MAX_U, char, char) ++
        both("pmaxuw", c.IG_VECTOR_MAX_U, short, short) ++
        both("pmaxud", c.IG_VECTOR_MAX_U, int, int) ++
        both("pavgb", c.IG_VECTOR_AVG_U, char, char) ++
        both("pavgw", c.IG_VECTOR_AVG_U, short, short) ++
        both("pmulhw", c.IG_VECTOR_MUL_HIGH_S, short, short) ++
        both("pmulhuw", c.IG_VECTOR_MUL_HIGH_U, short, short) ++
        both("pmulhrsw", c.IG_VECTOR_MUL_ROUND_S, short, short) ++
        both("psignb", c.IG_VECTOR_SIGN, char, char) ++
        both("psignw", c.IG_VECTOR_SIGN, short, short) ++
        both("psignd", c.IG_VECTOR_SIGN, int, int) ++
        both("pshufb", c.IG_VECTOR_SHUFFLE_BYTES, char, char) ++
        both("pabsb", c.IG_VECTOR_ABS, char, char) ++
        both("pabsw", c.IG_VECTOR_ABS, short, short) ++
        both("pabsd", c.IG_VECTOR_ABS, int, int) ++
        both("packsswb", c.IG_VECTOR_PACK_S, short, char) ++
        both("packssdw", c.IG_VECTOR_PACK_S, int, short) ++
        both("packuswb", c.IG_VECTOR_PACK_U, short, char) ++
        both("packusdw", c.IG_VECTOR_PACK_U, int, short) ++
        both("pmaddwd", c.IG_VECTOR_MUL_ADD_WORDS, short, int) ++
        both("pmaddubsw", c.IG_VECTOR_MUL_ADD_BYTES, char, short) ++
        both("pmuldq", c.IG_VECTOR_MUL_EVEN_S, int, long) ++
        both("pmuludq", c.IG_VECTOR_MUL_EVEN_U, int, long) ++
        both("psadbw", c.IG_VECTOR_SUM_ABS_DIFF, char, long) ++
        floats("minps", c.IG_VECTOR_FMIN, single, single) ++
        floats("minpd", c.IG_VECTOR_FMIN, double, double) ++
        floats("maxps", c.IG_VECTOR_FMAX, single, single) ++
        floats("maxpd", c.IG_VECTOR_FMAX, double, double) ++
        floats("sqrtps", c.IG_VECTOR_SQRT, single, single) ++
        floats("sqrtpd", c.IG_VECTOR_SQRT, double, double) ++
        floats("cvtdq2ps", c.IG_VECTOR_CONVERT, int, single) ++
        floats("cvtps2dq", c.IG_VECTOR_CONVERT, single, int) ++
        floats("cvttps2dq", c.IG_VECTOR_CONVERT_TRUNC, single, int) ++
        [_]Operation{
            operation("psllv4si", c.IG_VECTOR_SHL_EACH, int, 16, int, 16),
            operation("psllv8si", c.IG_VECTOR_SHL_EACH, int, 32, int, 32),
            operation("psllv2di", c.IG_VECTOR_SHL_EACH, long, 16, long, 16),
            operation("psllv4di", c.IG_VECTOR_SHL_EACH, long, 32, long, 32),
            operation("psrlv4si", c.IG_VECTOR_LSHR_EACH, int, 16, int, 16),
            operation("psrlv8si", c.IG_VECTOR_LSHR_EACH, int, 32, int, 32),
            operation("psrlv2di", c.IG_VECTOR_LSHR_EACH, long, 16, long, 16),
            operation("psrlv4di", c.IG_VECTOR_LSHR_EACH, long, 32, long, 32),
            operation("psrav4si", c.IG_VECTOR_ASHR_EACH, int, 16, int, 16),
            operation("psrav8si", c.IG_VECTOR_ASHR_EACH, int, 32, int, 32),
            operation("permvarsi256", c.IG_VECTOR_PERMUTE, int, 32, int, 32),
            operation("cvtps2pd256", c.IG_VECTOR_CONVERT, single, 16, double, 32),
            operation("cvtpd2ps256", c.IG_VECTOR_CONVERT, double, 32, single, 16),
            operation("cvtdq2pd256", c.IG_VECTOR_CONVERT, int, 16, double, 32),
            operation("cvtpd2dq256", c.IG_VECTOR_CONVERT, double, 32, int, 16),
            operation("cvttpd2dq256", c.IG_VECTOR_CONVERT_TRUNC, double, 32, int, 16),
            operation("pmovsxbw128", c.IG_VECTOR_EXTEND_S, char, 16, short, 16),
            operation("pmovsxbd128", c.IG_VECTOR_EXTEND_S, char, 16, int, 16),
            operation("pmovsxbq128", c.IG_VECTOR_EXTEND_S, char, 16, long, 16),
            operation("pmovsxwd128", c.IG_VECTOR_EXTEND_S, short, 16, int, 16),
            operation("pmovsxwq128", c.IG_VECTOR_EXTEND_S, short, 16, long, 16),
            operation("pmovsxdq128", c.IG_VECTOR_EXTEND_S, int, 16, long, 16),
            operation("pmovzxbw128", c.IG_VECTOR_EXTEND_U, char, 16, short, 16),
            operation("pmovzxbd128", c.IG_VECTOR_EXTEND_U, char, 16, int, 16),
            operation("pmovzxbq128", c.IG_VECTOR_EXTEND_U, char, 16, long, 16),
            operation("pmovzxwd128", c.IG_VECTOR_EXTEND_U, short, 16, int, 16),
            operation("pmovzxwq128", c.IG_VECTOR_EXTEND_U, short, 16, long, 16),
            operation("pmovzxdq128", c.IG_VECTOR_EXTEND_U, int, 16, long, 16),
            operation("pmovsxbw256", c.IG_VECTOR_EXTEND_S, char, 16, short, 32),
            operation("pmovsxbd256", c.IG_VECTOR_EXTEND_S, char, 16, int, 32),
            operation("pmovsxbq256", c.IG_VECTOR_EXTEND_S, char, 16, long, 32),
            operation("pmovsxwd256", c.IG_VECTOR_EXTEND_S, short, 16, int, 32),
            operation("pmovsxwq256", c.IG_VECTOR_EXTEND_S, short, 16, long, 32),
            operation("pmovsxdq256", c.IG_VECTOR_EXTEND_S, int, 16, long, 32),
            operation("pmovzxbw256", c.IG_VECTOR_EXTEND_U, char, 16, short, 32),
            operation("pmovzxbd256", c.IG_VECTOR_EXTEND_U, char, 16, int, 32),
            operation("pmovzxbq256", c.IG_VECTOR_EXTEND_U, char, 16, long, 32),
            operation("pmovzxwd256", c.IG_VECTOR_EXTEND_U, short, 16, int, 32),
            operation("pmovzxwq256", c.IG_VECTOR_EXTEND_U, short, 16, long, 32),
            operation("pmovzxdq256", c.IG_VECTOR_EXTEND_U, int, 16, long, 32),
        };
    return &entries;
}

const table = blk: {
    @setEvalBranchQuota(20000);
    const list = operations();
    var pairs: [list.len]struct { []const u8, Operation } = undefined;
    for (list, &pairs) |entry, *pair| pair.* = .{ entry.name, entry };
    break :blk std.StaticStringMap(Operation).initComptime(pairs);
};

const Shift = struct { op: c_int, element: types.Id };

fn shiftNamed(name: []const u8) ?Shift {
    const kinds = [_]struct { []const u8, c_int }{
        .{ "psll", c.IG_VECTOR_SHL_ALL },
        .{ "psrl", c.IG_VECTOR_LSHR_ALL },
        .{ "psra", c.IG_VECTOR_ASHR_ALL },
    };
    if (name.len < 5) return null;
    for (kinds) |kind| {
        if (!std.mem.startsWith(u8, name, kind[0])) continue;
        const element = switch (name[4]) {
            'w' => types.short_type,
            'd' => types.int_type,
            'q' => types.long_long,
            else => return null,
        };
        return .{ .op = kind[1], .element = element };
    }
    return null;
}

pub fn shape(ctx: *Context, node: u32, element: types.Id, bytes: u16) Error!types.Id {
    return vector.declare(ctx, node, element, bytes);
}

pub fn operand(ctx: *Context, node: u32, argument: u32, element: types.Id, bytes: u16) Error!*c.ig_value {
    return builtin.argument(ctx, argument, try shape(ctx, node, element, bytes));
}

pub fn number(ctx: *Context, node: u32, kind: types.Id, value: i64) Error!*c.ig_value {
    return (try expression.integer(ctx, node, kind, value)).value.?;
}

pub fn immediate(ctx: *Context, node: u32, argument: u32) Error!u32 {
    const found = try constant.evaluate(ctx, argument);
    if (found.value < 0 or found.value > 255) return ctx.fail(node, "an immediate from 0 to 255 is needed");
    return @intCast(found.value);
}

// NOTE: gcc's headers give the byte counts of `palignr` and the byte shifts in bits.
pub fn byteCount(ctx: *Context, node: u32, argument: u32) Error!u32 {
    const found = try constant.evaluate(ctx, argument);
    if (found.value < 0 or found.value > 255 * 8) return ctx.fail(node, "a byte count from 0 to 255 is needed");
    return @intCast(@divTrunc(found.value, 8));
}

fn emit(
    ctx: *Context,
    node: u32,
    op: c_int,
    imm: u32,
    a: *c.ig_value,
    b: ?*c.ig_value,
    result: types.Id,
) Error!Value {
    const made = c.ig_vector_op(ctx.function.?.builder, @intCast(op), imm, a, b, try ctx.irType(node, result));
    return .{ .type = result, .value = try ctx.check(node, made) };
}

fn run(ctx: *Context, node: u32, entry: Operation, arguments: []const u32) Error!Value {
    const unary = entry.op == c.IG_VECTOR_ABS or entry.op == c.IG_VECTOR_SQRT or
        entry.op == c.IG_VECTOR_CONVERT or entry.op == c.IG_VECTOR_CONVERT_TRUNC or
        entry.op == c.IG_VECTOR_EXTEND_S or entry.op == c.IG_VECTOR_EXTEND_U;
    if (arguments.len != @as(usize, if (unary) 1 else 2)) return ctx.fail(node, "wrong number of arguments");

    const a = try operand(ctx, node, arguments[0], entry.element, entry.bytes);
    const b = if (unary) null else try operand(ctx, node, arguments[1], entry.element, entry.bytes);
    const result = try shape(ctx, node, entry.result, entry.result_bytes);
    return emit(ctx, node, entry.op, 0, a, b, result);
}

// NOTE: bit 0 of the immediate picks the lane of the first operand and bit 4 that of the second, and the
// operation takes the low lanes, so the picked ones are moved there first.
fn carrylessMultiply(ctx: *Context, node: u32, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const selector = try immediate(ctx, node, arguments[2]);
    const kind = try shape(ctx, node, types.long_long, bytes);
    const count: u32 = bytes / 8;
    var picked: [2]*c.ig_value = undefined;
    for (&picked, [_]u32{ selector & 1, selector >> 4 & 1 }, arguments[0..2]) |*out, side, argument| {
        const value = try operand(ctx, node, argument, types.long_long, bytes);
        var mask: [4]u32 = undefined;
        for (mask[0..count], 0..) |*lane, index| lane.* = @intCast((index & ~@as(usize, 1)) + side);
        out.* = try ctx.check(node, c.ig_shuffle(ctx.function.?.builder, value, value, try ctx.irType(node, kind), &mask, count));
    }
    return emit(ctx, node, c.IG_VECTOR_CLMUL, 0, picked[0], picked[1], kind);
}

// NOTE: the count is an `int`, or the low 64 bits of an xmm register.
fn shift(ctx: *Context, node: u32, entry: Shift, bytes: u16, arguments: []const u32, scalar: bool) Error!Value {
    if (arguments.len != 2) return ctx.fail(node, "wrong number of arguments");
    const value = try operand(ctx, node, arguments[0], entry.element, bytes);
    const count = if (scalar) blk: {
        const given = try builtin.argument(ctx, arguments[1], types.unsigned_int);
        const widened = Value{ .type = types.unsigned_int, .value = given };
        break :blk (try expression.convert(ctx, node, widened, types.unsigned_long)).value.?;
    } else blk: {
        const given = try expression.rvalue(ctx, arguments[1]);
        const lanes = try expression.convert(ctx, node, given, try shape(ctx, node, types.long_long, 16));
        break :blk try ctx.check(node, c.ig_extract_lane(ctx.function.?.builder, lanes.value, 0));
    };
    return emit(ctx, node, entry.op, 0, value, count, try shape(ctx, node, entry.element, bytes));
}

fn round(ctx: *Context, node: u32, element: types.Id, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 2) return ctx.fail(node, "wrong number of arguments");
    const value = try operand(ctx, node, arguments[0], element, bytes);
    const mode = try immediate(ctx, node, arguments[1]);
    // NOTE: bit 2 asks for the current rounding direction, which C programs leave at nearest.
    const direction = if (mode & 4 != 0) 0 else mode & 3;
    return emit(ctx, node, c.IG_VECTOR_ROUND, direction, value, null, try shape(ctx, node, element, bytes));
}

fn compare(ctx: *Context, node: u32, element: types.Id, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const a = try operand(ctx, node, arguments[0], element, bytes);
    const b = try operand(ctx, node, arguments[1], element, bytes);
    const predicate = try immediate(ctx, node, arguments[2]);
    if (predicate > 31) return ctx.fail(node, "a comparison predicate goes from 0 to 31");

    const lanes: types.Id = if (element == types.float_type) types.int_type else types.long_long;
    const mask = try shape(ctx, node, lanes, bytes);
    const made = try emit(ctx, node, c.IG_VECTOR_FCOMPARE, predicate, a, b, mask);
    return vector.convert(ctx, node, made, try shape(ctx, node, element, bytes));
}

fn blendByMask(ctx: *Context, node: u32, element: types.Id, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 3) return ctx.fail(node, "wrong number of arguments");
    const b = ctx.function.?.builder;
    const lane: types.Id = switch (element) {
        types.float_type => types.int_type,
        types.double_type => types.long_long,
        else => types.signed_char,
    };
    const kind = try shape(ctx, node, lane, bytes);
    var sides: [3]*c.ig_value = undefined;
    for (&sides, arguments) |*side, argument| {
        const given = try expression.rvalue(ctx, argument);
        side.* = (try expression.convert(ctx, node, given, kind)).value.?;
    }
    const ty = try ctx.irType(node, kind);
    const zero = try vector.zero(ctx, node, kind);
    const chosen = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_SLT, sides[2], zero));
    const mask = try ctx.check(node, c.ig_sext(b, chosen, ty));
    const differ = try ctx.check(node, c.ig_xor(b, sides[0], sides[1], 0));
    const kept = try ctx.check(node, c.ig_and(b, differ, mask, 0));
    const mixed = try ctx.check(node, c.ig_xor(b, sides[0], kept, 0));
    const made = Value{ .type = kind, .value = mixed };
    return vector.convert(ctx, node, made, try shape(ctx, node, element, bytes));
}

fn moveMask(ctx: *Context, node: u32, element: types.Id, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 1) return ctx.fail(node, "wrong number of arguments");
    const value = try operand(ctx, node, arguments[0], element, bytes);
    return emit(ctx, node, c.IG_VECTOR_MOVE_MASK, 0, value, null, types.int_type);
}

const Flag = enum { zero, carry, neither };

fn testBits(ctx: *Context, node: u32, flag: Flag, bytes: u16, arguments: []const u32) Error!Value {
    if (arguments.len != 2) return ctx.fail(node, "wrong number of arguments");
    const a = try operand(ctx, node, arguments[0], types.long_long, bytes);
    const b = try operand(ctx, node, arguments[1], types.long_long, bytes);
    if (flag == .zero) return emit(ctx, node, c.IG_VECTOR_TEST_ZERO, 0, a, b, types.int_type);
    if (flag == .carry) return emit(ctx, node, c.IG_VECTOR_TEST_CARRY, 0, a, b, types.int_type);

    const zero = try emit(ctx, node, c.IG_VECTOR_TEST_ZERO, 0, a, b, types.int_type);
    const carry = try emit(ctx, node, c.IG_VECTOR_TEST_CARRY, 0, a, b, types.int_type);
    const builder = ctx.function.?.builder;
    const either = try ctx.check(node, c.ig_or(builder, zero.value, carry.value, 0));
    const one = try number(ctx, node, types.int_type, 1);
    return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_xor(builder, either, one, 0)) };
}

fn widthSuffix(name: []const u8, stem: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, name, stem)) return null;
    const rest = name[stem.len..];
    if (std.mem.eql(u8, rest, "128")) return 16;
    if (std.mem.eql(u8, rest, "256")) return 32;
    return null;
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
    const last = try number(ctx, node, types.long_type, @intCast(16 / size - 1));
    const wrapped = try ctx.check(node, c.ig_and(b, index, last, 0));
    const stride = try number(ctx, node, types.long_type, @intCast(size));
    const offset = try ctx.check(node, c.ig_mul(b, wrapped, stride, 0));
    return ctx.check(node, c.ig_ptradd(b, base, offset, 0));
}

fn extract(ctx: *Context, node: u32, arguments: []const u32, element: types.Id) Error!Value {
    const base = try spill(ctx, node, try operand(ctx, node, arguments[0], element, 16));
    const index = try builtin.argument(ctx, arguments[1], types.long_type);
    const address = try laneAddress(ctx, node, base, index, element);
    const ty = try ctx.irType(node, element);
    return .{ .type = element, .value = try ctx.check(node, c.ig_load(ctx.function.?.builder, ty, address, 0, 0)) };
}

fn insert(ctx: *Context, node: u32, arguments: []const u32, element: types.Id) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, element, 16);
    const base = try spill(ctx, node, try builtin.argument(ctx, arguments[0], kind));
    const value = try builtin.argument(ctx, arguments[1], element);
    const index = try builtin.argument(ctx, arguments[2], types.long_type);
    _ = try ctx.check(node, c.ig_store(b, try laneAddress(ctx, node, base, index, element), value, 0, 0));
    const ty = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_load(b, ty, base, 0, 0)) };
}

fn laneBuiltin(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const eql = std.mem.eql;
    const kinds = [_]struct { []const u8, types.Id }{
        .{ "v16qi", types.char_type }, .{ "v8hi", types.short_type }, .{ "v4si", types.int_type },
        .{ "v2di", types.long_type },  .{ "v4sf", types.float_type }, .{ "v2df", types.double_type },
    };
    for (kinds) |entry| {
        const tail = entry[0];
        if (std.mem.startsWith(u8, name, "vec_ext_") and eql(u8, name["vec_ext_".len..], tail) and arguments.len == 2) {
            return try extract(ctx, node, arguments, entry[1]);
        }
        if (std.mem.startsWith(u8, name, "vec_set_") and eql(u8, name["vec_set_".len..], tail) and arguments.len == 3) {
            return try insert(ctx, node, arguments, entry[1]);
        }
    }
    return null;
}

fn andNot(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const b = ctx.function.?.builder;
    const kind = try shape(ctx, node, types.long_type, 16);
    var sides: [2]*c.ig_value = undefined;
    for (&sides, arguments) |*side, argument| {
        const given = try expression.rvalue(ctx, argument);
        side.* = (try expression.convert(ctx, node, given, kind)).value.?;
    }
    const scalar = try number(ctx, node, types.long_type, -1);
    const ones = try ctx.check(node, c.ig_splat(b, scalar, try ctx.irType(node, kind)));
    const inverted = try ctx.check(node, c.ig_xor(b, sides[0], ones, 0));
    return .{ .type = kind, .value = try ctx.check(node, c.ig_and(b, inverted, sides[1], 0)) };
}

pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const eql = std.mem.eql;
    if (eql(u8, name, "pclmulqdq128")) return try carrylessMultiply(ctx, node, 16, arguments);
    if (eql(u8, name, "vpclmulqdq_v4di")) return try carrylessMultiply(ctx, node, 32, arguments);
    if (table.get(name)) |entry| return try run(ctx, node, entry, arguments);
    if (try x86_sse.call(ctx, node, name, arguments)) |result| return result;

    if (name.len >= 8) {
        const stem = name[0 .. name.len - 3];
        const bytes: ?u16 = widthSuffix(name, stem);
        if (bytes) |width| {
            if (shiftNamed(stem)) |entry| {
                if (stem.len == 5) return try shift(ctx, node, entry, width, arguments, false);
                if (stem.len == 6 and stem[5] == 'i') return try shift(ctx, node, entry, width, arguments, true);
            }
        }
    }

    const rounds = [_]struct { []const u8, types.Id, u16 }{
        .{ "roundps", types.float_type, 16 },  .{ "roundps256", types.float_type, 32 },
        .{ "roundpd", types.double_type, 16 }, .{ "roundpd256", types.double_type, 32 },
    };
    for (rounds) |entry| {
        if (eql(u8, name, entry[0])) return try round(ctx, node, entry[1], entry[2], arguments);
    }
    const compares = [_]struct { []const u8, types.Id, u16 }{
        .{ "cmpps", types.float_type, 16 },  .{ "cmpps256", types.float_type, 32 },
        .{ "cmppd", types.double_type, 16 }, .{ "cmppd256", types.double_type, 32 },
    };
    for (compares) |entry| {
        if (eql(u8, name, entry[0])) return try compare(ctx, node, entry[1], entry[2], arguments);
    }
    const masks = [_]struct { []const u8, types.Id, u16 }{
        .{ "pmovmskb128", types.signed_char, 16 }, .{ "pmovmskb256", types.signed_char, 32 },
        .{ "movmskps", types.float_type, 16 },     .{ "movmskps256", types.float_type, 32 },
        .{ "movmskpd", types.double_type, 16 },    .{ "movmskpd256", types.double_type, 32 },
    };
    for (masks) |entry| {
        if (eql(u8, name, entry[0])) return try moveMask(ctx, node, entry[1], entry[2], arguments);
    }
    const blends = [_]struct { []const u8, types.Id, u16 }{
        .{ "pblendvb128", types.signed_char, 16 }, .{ "pblendvb256", types.signed_char, 32 },
        .{ "blendvps", types.float_type, 16 },     .{ "blendvps256", types.float_type, 32 },
        .{ "blendvpd", types.double_type, 16 },    .{ "blendvpd256", types.double_type, 32 },
    };
    for (blends) |entry| {
        if (eql(u8, name, entry[0])) return try blendByMask(ctx, node, entry[1], entry[2], arguments);
    }
    if (widthSuffix(name, "ptestz")) |bytes| return try testBits(ctx, node, .zero, bytes, arguments);
    if (widthSuffix(name, "ptestc")) |bytes| return try testBits(ctx, node, .carry, bytes, arguments);
    if (widthSuffix(name, "ptestnzc")) |bytes| return try testBits(ctx, node, .neither, bytes, arguments);

    if (try x86_shuffle.call(ctx, node, name, arguments)) |result| return result;
    if (try laneBuiltin(ctx, node, name, arguments)) |result| return result;
    if (eql(u8, name, "pandn128") and arguments.len == 2) return try andNot(ctx, node, arguments);
    if (eql(u8, name, "prefetch") and arguments.len > 0) return try builtin.prefetch(ctx, node, arguments);
    return null;
}

pub fn cpuSupports(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const features = [_]struct { []const u8, u5 }{
        .{ "cmov", 0 },     .{ "mmx", 1 },    .{ "popcnt", 2 }, .{ "sse", 3 },    .{ "sse2", 4 },
        .{ "sse3", 5 },     .{ "ssse3", 6 },  .{ "sse4.1", 7 }, .{ "sse4.2", 8 }, .{ "avx", 9 },
        .{ "avx2", 10 },    .{ "sse4a", 11 }, .{ "fma4", 12 },  .{ "xop", 13 },   .{ "fma", 14 },
        .{ "avx512f", 15 }, .{ "bmi", 16 },   .{ "bmi2", 17 },  .{ "aes", 18 },   .{ "pclmul", 19 },
    };
    if (arguments.len != 1 or ctx.tag(arguments[0]) != .string) {
        return ctx.fail(node, "__builtin_cpu_supports takes a string literal");
    }
    const wanted = try ctx.joinedStrings(ctx.tree.nodes.items(.token)[arguments[0]]);
    const bit = for (features) |feature| {
        if (std.mem.eql(u8, wanted, feature[0])) break feature[1];
    } else return ctx.fail(node, "__builtin_cpu_supports does not know this feature");

    const b = ctx.function.?.builder;
    const word = try ctx.irType(node, types.int_type);
    const model = try ctx.check(node, c.ig_global_new(ctx.module, "__cpu_model", word, 1));
    const base = try ctx.check(node, c.ig_global_addr(b, model));
    // NOTE: the feature word follows the vendor, type and subtype.
    const address = try ctx.check(node, c.ig_ptradd(b, base, try number(ctx, node, types.long_type, 12), 0));
    const bits = try ctx.check(node, c.ig_load(b, word, address, 0, 0));
    const mask = try number(ctx, node, types.int_type, @as(i64, 1) << bit);
    const found = try ctx.check(node, c.ig_and(b, bits, mask, 0));
    return .{ .type = types.int_type, .value = found };
}
