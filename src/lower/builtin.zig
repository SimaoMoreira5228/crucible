const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");
const library = @import("library.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

fn list(ctx: *Context, node: u32) Error!*c.ig_value {
    const value = try expression.rvalue(ctx, node);
    if (ctx.types.get(value.type).kind != .pointer) return ctx.fail(node, "not a va_list");
    return value.value.?;
}

pub fn argument(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_value {
    const value = try expression.convert(ctx, node, try expression.rvalue(ctx, node), kind);
    return value.value.?;
}

fn swapBytes(ctx: *Context, node: u32, operand: u32, kind: types.Id) Error!Value {
    const value = try argument(ctx, operand, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_byteswap(ctx.function.?.builder, value)) };
}

const Count = enum { set, leading, trailing, first };

// NOTE: leading and trailing zeros are counted as the bits set in a mask that covers them.
fn countBits(ctx: *Context, node: u32, operand: u32, kind: types.Id, count: Count) Error!Value {
    const b = ctx.function.?.builder;
    var value = try argument(ctx, operand, kind);
    const ty = try ctx.irType(node, kind);
    const bits = ctx.types.get(kind).bits;
    const ones = try ctx.check(node, c.ig_const_int(b, ty, -1));
    const given = value;
    switch (count) {
        .set => {},
        .leading => {
            var shift: u16 = 1;
            while (shift < bits) : (shift *= 2) {
                const amount = try ctx.check(node, c.ig_const_int(b, ty, shift));
                value = try ctx.check(node, c.ig_or(b, value, try ctx.check(node, c.ig_lshr(b, value, amount, 0)), 0));
            }
            value = try ctx.check(node, c.ig_xor(b, value, ones, 0));
        },
        .trailing, .first => {
            const below = try ctx.check(node, c.ig_add(b, value, ones, 0));
            value = try ctx.check(node, c.ig_and(b, try ctx.check(node, c.ig_xor(b, value, ones, 0)), below, 0));
        },
    }
    var counted = try ctx.check(node, c.ig_popcount(b, value));
    // NOTE: `ffs` counts from one, and gives zero for zero.
    if (count == .first) {
        const zero = try ctx.check(node, c.ig_const_int(b, ty, 0));
        const one = try ctx.check(node, c.ig_const_int(b, ty, 1));
        const empty = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_EQ, given, zero));
        counted = try ctx.check(node, c.ig_select(b, empty, zero, try ctx.check(node, c.ig_add(b, counted, one, 0))));
    }
    const result = Value{ .type = kind, .value = counted };
    return expression.convert(ctx, node, result, types.int_type);
}

const Checked = enum { add, sub, mul };

fn overflow(ctx: *Context, node: u32, arguments: []const u32, operation: Checked) Error!Value {
    const b = ctx.function.?.builder;
    const left = try expression.rvalue(ctx, arguments[0]);
    const right = try expression.rvalue(ctx, arguments[1]);
    const out = try expression.rvalue(ctx, arguments[2]);
    const pointer = ctx.types.get(out.type);
    if (pointer.kind != .pointer or !ctx.types.isInteger(pointer.child)) return ctx.fail(node, "not a pointer to an integer");

    const kind = pointer.child;
    const target = ctx.types.get(kind);
    // TODO: operands the result type cannot hold need the sum computed wider.
    for ([_]Value{ left, right }, arguments[0..2]) |operand, source| {
        const found = ctx.types.get(operand.type);
        const narrower = found.signed == target.signed and found.bits <= target.bits;
        const small = if (constant.evaluate(ctx, source)) |known| known.value >= 0 else |err| switch (err) {
            error.CompileFailed => false,
            else => return err,
        };
        if (!ctx.types.isInteger(operand.type) or !(narrower or small)) {
            return ctx.fail(node, "mixed types in an overflow builtin are not supported yet");
        }
    }
    const x = (try expression.convert(ctx, node, left, kind)).value;
    const y = (try expression.convert(ctx, node, right, kind)).value;
    const signed = target.signed;
    const pair = switch (operation) {
        .add => if (signed) c.ig_add_ovf_s(b, x, y) else c.ig_add_ovf_u(b, x, y),
        .sub => if (signed) c.ig_sub_ovf_s(b, x, y) else c.ig_sub_ovf_u(b, x, y),
        .mul => if (signed) c.ig_mul_ovf_s(b, x, y) else c.ig_mul_ovf_u(b, x, y),
    };
    const result = try ctx.check(node, c.ig_extract(b, try ctx.check(node, pair), 0));
    _ = try expression.write(ctx, node, .{ .type = kind, .target = .{ .address = out.value.? } }, .{ .type = kind, .value = result });
    const flag = try ctx.check(node, c.ig_extract(b, pair, 1));
    const ty = try ctx.irType(node, types.bool_type);
    return .{ .type = types.bool_type, .value = try ctx.check(node, c.ig_zext(b, flag, ty)) };
}

// NOTE: the C11 orders in gcc's numbering, of which `consume` is treated as `acquire`.
fn ordering(ctx: *Context, node: u32) Error!c.ig_ordering {
    const orders = [_]c.ig_ordering{
        c.IG_ORDERING_RELAXED, c.IG_ORDERING_ACQUIRE, c.IG_ORDERING_ACQUIRE,
        c.IG_ORDERING_RELEASE, c.IG_ORDERING_ACQ_REL, c.IG_ORDERING_SEQ_CST,
    };
    const found = constant.evaluate(ctx, node) catch |err| switch (err) {
        error.CompileFailed => return c.IG_ORDERING_SEQ_CST,
        else => return err,
    };
    if (found.value < 0 or found.value >= orders.len) return ctx.fail(node, "invalid memory order");
    return orders[@intCast(found.value)];
}

const Target = struct {
    address: *c.ig_value,
    type: types.Id,
};

fn atomicTarget(ctx: *Context, node: u32) Error!Target {
    const value = try expression.rvalue(ctx, node);
    const pointer = ctx.types.get(value.type);
    if (pointer.kind != .pointer or !ctx.types.isScalar(pointer.child)) return ctx.fail(node, "not a pointer to a scalar");
    return .{ .address = value.value.?, .type = pointer.child };
}

fn atomic(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const b = ctx.function.?.builder;
    const eql = std.mem.eql;
    if (eql(u8, name, "__sync_synchronize")) {
        _ = try ctx.check(node, c.ig_fence(b, c.IG_ORDERING_SEQ_CST));
        return .{ .type = types.void_type };
    }
    if (eql(u8, name, "__atomic_load_n") and arguments.len == 2) {
        const target = try atomicTarget(ctx, arguments[0]);
        const order = try ordering(ctx, arguments[1]);
        const size = ctx.types.alignment(target.type);
        const ty = try ctx.irType(node, target.type);
        const value = try ctx.check(node, c.ig_atomic_load(b, ty, target.address, order, size));
        return .{ .type = target.type, .value = value };
    }
    if (eql(u8, name, "__atomic_store_n") and arguments.len == 3) {
        const target = try atomicTarget(ctx, arguments[0]);
        const value = try argument(ctx, arguments[1], target.type);
        const order = try ordering(ctx, arguments[2]);
        const size = ctx.types.alignment(target.type);
        _ = try ctx.check(node, c.ig_atomic_store(b, target.address, value, order, size));
        return .{ .type = types.void_type };
    }
    return null;
}

fn floatingConstant(ctx: *Context, node: u32, kind: types.Id, value: f64) Error!Value {
    const ty = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_const_float(ctx.function.?.builder, ty, value)) };
}

// NOTE: null when the name is not a builtin that is handled here.
pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    if (try atomic(ctx, node, name, arguments)) |result| return result;
    if (!std.mem.startsWith(u8, name, "__builtin_")) return null;
    const rest = name["__builtin_".len..];
    const eql = std.mem.eql;
    const b = ctx.function.?.builder;
    const none = Value{ .type = types.void_type };

    if (eql(u8, rest, "unreachable") or eql(u8, rest, "trap")) {
        try ctx.succeed(node, c.ig_builder_unreachable(b));
        ctx.function.?.terminated = true;
        return none;
    }
    if (eql(u8, rest, "inf") or eql(u8, rest, "huge_val")) return try floatingConstant(ctx, node, types.double_type, std.math.inf(f64));
    if (eql(u8, rest, "inff") or eql(u8, rest, "huge_valf")) return try floatingConstant(ctx, node, types.float_type, std.math.inf(f64));
    if (eql(u8, rest, "nan")) return try floatingConstant(ctx, node, types.double_type, std.math.nan(f64));
    if (eql(u8, rest, "nanf")) return try floatingConstant(ctx, node, types.float_type, std.math.nan(f64));

    if (library.find(rest)) |found| return try library.call(ctx, node, found, arguments);
    if (arguments.len == 0) return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
    if (eql(u8, rest, "va_start") or eql(u8, rest, "c23_va_start")) {
        try ctx.succeed(node, c.ig_va_start(b, try list(ctx, arguments[0])));
        return none;
    }
    if (eql(u8, rest, "va_end")) {
        _ = try list(ctx, arguments[0]);
        return none;
    }
    if (eql(u8, rest, "va_copy") and arguments.len == 2) {
        const size = ctx.types.size(ctx.va_list).?;
        try expression.memory(ctx, node, "memcpy", try list(ctx, arguments[0]), try list(ctx, arguments[1]), size);
        return none;
    }
    if (eql(u8, rest, "expect")) {
        return try expression.convert(ctx, node, try expression.rvalue(ctx, arguments[0]), types.long_type);
    }
    if (eql(u8, rest, "constant_p")) {
        const folded = if (constant.evaluate(ctx, arguments[0])) |_| true else |err| switch (err) {
            error.CompileFailed => false,
            else => return err,
        };
        return try expression.integer(ctx, node, types.int_type, @intFromBool(folded));
    }
    const counts = [_]struct { []const u8, types.Id, Count }{
        .{ "popcount", types.unsigned_int, .set },         .{ "popcountl", types.unsigned_long, .set },
        .{ "popcountll", types.unsigned_long_long, .set }, .{ "clz", types.unsigned_int, .leading },
        .{ "clzl", types.unsigned_long, .leading },        .{ "clzll", types.unsigned_long_long, .leading },
        .{ "ctz", types.unsigned_int, .trailing },         .{ "ctzl", types.unsigned_long, .trailing },
        .{ "ctzll", types.unsigned_long_long, .trailing }, .{ "ffs", types.int_type, .first },
        .{ "ffsl", types.long_type, .first },              .{ "ffsll", types.long_long, .first },
    };
    for (counts) |entry| {
        if (eql(u8, rest, entry[0])) return try countBits(ctx, node, arguments[0], entry[1], entry[2]);
    }
    if (arguments.len == 3) {
        if (eql(u8, rest, "add_overflow")) return try overflow(ctx, node, arguments, .add);
        if (eql(u8, rest, "sub_overflow")) return try overflow(ctx, node, arguments, .sub);
        if (eql(u8, rest, "mul_overflow")) return try overflow(ctx, node, arguments, .mul);
    }
    if (eql(u8, rest, "prefetch")) {
        _ = try expression.rvalue(ctx, arguments[0]);
        return none;
    }
    if (eql(u8, rest, "bswap16")) return try swapBytes(ctx, node, arguments[0], types.unsigned_short);
    if (eql(u8, rest, "bswap32")) return try swapBytes(ctx, node, arguments[0], types.unsigned_int);
    if (eql(u8, rest, "bswap64")) return try swapBytes(ctx, node, arguments[0], types.unsigned_long);
    return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
}
