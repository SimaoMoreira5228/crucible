const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const extended = @import("../sema/extended.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");
const atomic = @import("atomic.zig");
const library = @import("library.zig");
const classify = @import("classify.zig");
const x86_builtin = @import("x86_builtin.zig");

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
    const value = try argument(ctx, operand, kind);
    const ty = try ctx.irType(node, kind);
    const given = value;
    var counted = try ctx.check(node, switch (count) {
        .set => c.ig_popcount(b, value),
        .leading => c.ig_clz(b, value),
        .trailing, .first => c.ig_ctz(b, value),
    });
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

// NOTE: unlike a variable length array, this lasts until the function returns.
fn stackMemory(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    if (arguments.len == 0) return ctx.fail(node, "wrong number of arguments");
    const function = ctx.function.?;
    const given = try expression.rvalue(ctx, arguments[0]);
    const size = try expression.convert(ctx, node, given, types.unsigned_long);
    // NOTE: a constant size makes one fixed slot, which would be handed out again on the next turn of a loop.
    const fixed = if (constant.evaluate(ctx, arguments[0])) |_| true else |err| switch (err) {
        error.CompileFailed => false,
        else => return err,
    };
    if (fixed and (function.loop != null or function.labels.count() > 0)) {
        return ctx.fail(node, "alloca of a constant size in a loop is not supported yet");
    }
    const byte = try ctx.irType(node, types.char_type);
    const address = try ctx.check(node, c.ig_alloca(function.builder, byte, size.value, 16));
    return .{ .type = try ctx.types.pointer(ctx.arena, types.void_type), .value = address };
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

pub fn floatingConstant(ctx: *Context, node: u32, kind: types.Id, value: f64) Error!Value {
    const ty = try ctx.irType(node, kind);
    if (ctx.isExtended(kind)) {
        const wide = extended.Extended.fromDouble(value);
        return .{ .type = kind, .value = try ctx.extendedConstant(node, wide) };
    }
    return .{ .type = kind, .value = try ctx.check(node, c.ig_const_float(ctx.function.?.builder, ty, value)) };
}

// NOTE: an optional constant argument of a hint, which a header may pass on from a parameter.
fn hint(ctx: *Context, arguments: []const u32, index: usize, limit: u32, default: u32) Error!u32 {
    if (index >= arguments.len) return default;
    const found = constant.evaluate(ctx, arguments[index]) catch |err| switch (err) {
        error.CompileFailed => return default,
        else => return err,
    };
    return if (found.value >= 0 and found.value <= limit) @intCast(found.value) else default;
}

pub fn prefetch(ctx: *Context, node: u32, arguments: []const u32) Error!Value {
    const address = try expression.rvalue(ctx, arguments[0]);
    const write = try hint(ctx, arguments, 1, 1, 0);
    const locality = try hint(ctx, arguments, 2, 3, 3);
    try ctx.succeed(node, c.ig_prefetch(ctx.function.?.builder, address.value.?, @intCast(write), locality));
    return .{ .type = types.void_type };
}

// NOTE: null when the name is not a builtin that is handled here.
pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    if (try atomic.builtin(ctx, node, name, arguments)) |result| return result;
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
    if (eql(u8, rest, "infl") or eql(u8, rest, "huge_vall")) {
        return try floatingConstant(ctx, node, types.long_double, std.math.inf(f64));
    }
    // NOTE: computed in place, where a call would need libm.
    if (eql(u8, rest, "fabsl") and arguments.len == 1) {
        const value = try argument(ctx, arguments[0], types.long_double);
        return .{ .type = types.long_double, .value = try ctx.check(node, c.ig_fabs(b, value, 0)) };
    }
    if (eql(u8, rest, "nanl")) return try floatingConstant(ctx, node, types.long_double, std.math.nan(f64));

    if (library.find(rest)) |found| return try library.call(ctx, node, found, arguments);
    if (try classify.call(ctx, node, rest, arguments)) |result| return result;
    // NOTE: a hint to a processor that is waiting in a loop, which may be left out.
    if (eql(u8, rest, "ia32_pause")) return none;
    if (std.mem.startsWith(u8, rest, "ia32_")) {
        if (try x86_builtin.call(ctx, node, rest["ia32_".len..], arguments)) |result| return result;
    }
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
    if (eql(u8, rest, "alloca") or eql(u8, rest, "alloca_with_align")) return try stackMemory(ctx, node, arguments);
    if (eql(u8, rest, "prefetch")) return try prefetch(ctx, node, arguments);
    if (eql(u8, rest, "bswap16")) return try swapBytes(ctx, node, arguments[0], types.unsigned_short);
    if (eql(u8, rest, "bswap32")) return try swapBytes(ctx, node, arguments[0], types.unsigned_int);
    if (eql(u8, rest, "bswap64")) return try swapBytes(ctx, node, arguments[0], types.unsigned_long);
    return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "{s} is not supported yet", .{name}));
}
