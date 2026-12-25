const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

fn list(ctx: *Context, node: u32) Error!*c.ig_value {
    const value = try expression.rvalue(ctx, node);
    if (ctx.types.get(value.type).kind != .pointer) return ctx.fail(node, "not a va_list");
    return value.value.?;
}

fn argument(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_value {
    const value = try expression.convert(ctx, node, try expression.rvalue(ctx, node), kind);
    return value.value.?;
}

fn swapBytes(ctx: *Context, node: u32, operand: u32, kind: types.Id) Error!Value {
    const value = try argument(ctx, operand, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_byteswap(ctx.function.?.builder, value)) };
}

const Count = enum { set, leading, trailing };

// NOTE: leading and trailing zeros are counted as the bits set in a mask that covers them.
fn countBits(ctx: *Context, node: u32, operand: u32, kind: types.Id, count: Count) Error!Value {
    const b = ctx.function.?.builder;
    var value = try argument(ctx, operand, kind);
    const ty = try ctx.irType(node, kind);
    const bits = ctx.types.get(kind).bits;
    const ones = try ctx.check(node, c.ig_const_int(b, ty, -1));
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
        .trailing => {
            const below = try ctx.check(node, c.ig_add(b, value, ones, 0));
            value = try ctx.check(node, c.ig_and(b, try ctx.check(node, c.ig_xor(b, value, ones, 0)), below, 0));
        },
    }
    const result = Value{ .type = kind, .value = try ctx.check(node, c.ig_popcount(b, value)) };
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

const Library = struct {
    name: [:0]const u8,
    result: types.Id,
    parameters: []const types.Id,
};

// NOTE: builtins that are only another name for a C library function. A pointer is listed as `void`.
const library = blk: {
    const pointer = types.void_type;
    const size = types.unsigned_long;
    break :blk [_]Library{
        .{ .name = "memcpy", .result = pointer, .parameters = &.{ pointer, pointer, size } },
        .{ .name = "memmove", .result = pointer, .parameters = &.{ pointer, pointer, size } },
        .{ .name = "memset", .result = pointer, .parameters = &.{ pointer, types.int_type, size } },
        .{ .name = "memcmp", .result = types.int_type, .parameters = &.{ pointer, pointer, size } },
        .{ .name = "strlen", .result = size, .parameters = &.{pointer} },
        .{ .name = "strcmp", .result = types.int_type, .parameters = &.{ pointer, pointer } },
        .{ .name = "abs", .result = types.int_type, .parameters = &.{types.int_type} },
        .{ .name = "labs", .result = types.long_type, .parameters = &.{types.long_type} },
    };
};

fn libraryCall(ctx: *Context, node: u32, found: Library, arguments: []const u32) Error!Value {
    if (arguments.len != found.parameters.len) return ctx.fail(node, "wrong number of arguments");
    const address = try ctx.types.pointer(ctx.arena, types.void_type);
    const values = try ctx.arena.alloc(?*c.ig_value, arguments.len);
    for (arguments, found.parameters, values) |source, kind, *value| {
        const wanted = if (kind == types.void_type) address else kind;
        value.* = try argument(ctx, source, wanted);
    }
    const result = if (found.result == types.void_type) address else found.result;
    const ty = try ctx.irType(node, result);
    const builder = ctx.function.?.builder;
    const emitted = c.ig_call_symbol(builder, found.name.ptr, ty, values.ptr, values.len, c.IG_CC_C);
    return .{ .type = result, .value = try ctx.check(node, emitted) };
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

    for (library) |found| {
        if (eql(u8, rest, found.name)) return try libraryCall(ctx, node, found, arguments);
    }
    if (arguments.len == 0) return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
    if (eql(u8, rest, "va_start") or eql(u8, rest, "c23_va_start")) {
        try ctx.succeed(node, c.ig_va_start(b, try list(ctx, arguments[0])));
        return none;
    }
    if (eql(u8, rest, "va_end")) return none;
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
        .{ "ctzll", types.unsigned_long_long, .trailing },
    };
    for (counts) |entry| {
        if (eql(u8, rest, entry[0])) return try countBits(ctx, node, arguments[0], entry[1], entry[2]);
    }
    if (arguments.len == 3) {
        if (eql(u8, rest, "add_overflow")) return try overflow(ctx, node, arguments, .add);
        if (eql(u8, rest, "sub_overflow")) return try overflow(ctx, node, arguments, .sub);
        if (eql(u8, rest, "mul_overflow")) return try overflow(ctx, node, arguments, .mul);
    }
    if (eql(u8, rest, "prefetch")) return none;
    if (eql(u8, rest, "bswap16")) return try swapBytes(ctx, node, arguments[0], types.unsigned_short);
    if (eql(u8, rest, "bswap32")) return try swapBytes(ctx, node, arguments[0], types.unsigned_int);
    if (eql(u8, rest, "bswap64")) return try swapBytes(ctx, node, arguments[0], types.unsigned_long);
    return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
}
