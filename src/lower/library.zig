const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const builtin = @import("builtin.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: C library functions gcc knows without a declaration. The first letter of `signature` is the result and
// the rest are the parameters: v void, p pointer, i int, l long, z size_t, d double, f float,
// e long double. A final `.` means
// more arguments may follow.
pub const Function = struct {
    name: [:0]const u8,
    signature: []const u8,
};

const functions = [_]Function{
    .{ .name = "abort", .signature = "v" },        .{ .name = "exit", .signature = "vi" },
    .{ .name = "_exit", .signature = "vi" },       .{ .name = "printf", .signature = "ip." },
    .{ .name = "fprintf", .signature = "ipp." },   .{ .name = "sprintf", .signature = "ipp." },
    .{ .name = "snprintf", .signature = "ipzp." }, .{ .name = "puts", .signature = "ip" },
    .{ .name = "putchar", .signature = "ii" },     .{ .name = "malloc", .signature = "pz" },
    .{ .name = "calloc", .signature = "pzz" },     .{ .name = "realloc", .signature = "ppz" },
    .{ .name = "free", .signature = "vp" },        .{ .name = "memcpy", .signature = "pppz" },
    .{ .name = "memmove", .signature = "pppz" },   .{ .name = "memset", .signature = "ppiz" },
    .{ .name = "memcmp", .signature = "ippz" },    .{ .name = "memchr", .signature = "ppiz" },
    .{ .name = "strlen", .signature = "zp" },      .{ .name = "strcmp", .signature = "ipp" },
    .{ .name = "strncmp", .signature = "ippz" },   .{ .name = "strcpy", .signature = "ppp" },
    .{ .name = "strncpy", .signature = "pppz" },   .{ .name = "strcat", .signature = "ppp" },
    .{ .name = "strncat", .signature = "pppz" },   .{ .name = "strchr", .signature = "ppi" },
    .{ .name = "strrchr", .signature = "ppi" },    .{ .name = "strstr", .signature = "ppp" },
    .{ .name = "abs", .signature = "ii" },         .{ .name = "labs", .signature = "ll" },
    .{ .name = "llabs", .signature = "ll" },       .{ .name = "fabs", .signature = "dd" },
    .{ .name = "fabsf", .signature = "ff" },       .{ .name = "sqrt", .signature = "dd" },
    .{ .name = "sqrtf", .signature = "ff" },       .{ .name = "copysign", .signature = "ddd" },
    .{ .name = "copysignf", .signature = "fff" },  .{ .name = "fabsl", .signature = "ee" },
    .{ .name = "sqrtl", .signature = "ee" },       .{ .name = "copysignl", .signature = "eee" },
};

pub fn find(name: []const u8) ?Function {
    for (functions) |function| {
        if (std.mem.eql(u8, function.name, name)) return function;
    }
    return null;
}

fn typeFor(ctx: *Context, code: u8) Error!types.Id {
    return switch (code) {
        'p' => ctx.types.pointer(ctx.arena, types.void_type),
        'i' => types.int_type,
        'l' => types.long_type,
        'z' => types.unsigned_long,
        'd' => types.double_type,
        'f' => types.float_type,
        'e' => types.long_double,
        else => types.void_type,
    };
}

// NOTE: computed in place as gcc does, so that a program using these links without libm.
pub fn absoluteOperand(name: []const u8) ?types.Id {
    if (std.mem.eql(u8, name, "fabs")) return types.double_type;
    if (std.mem.eql(u8, name, "fabsf")) return types.float_type;
    return null;
}

pub fn absolute(ctx: *Context, node: u32, kind: types.Id, argument: u32) Error!Value {
    const operand = try builtin.argument(ctx, argument, kind);
    const emitted = c.ig_fabs(ctx.function.?.builder, operand, 0);
    return .{ .type = kind, .value = try ctx.check(node, emitted) };
}

pub fn call(ctx: *Context, node: u32, function: Function, arguments: []const u32) Error!Value {
    const variadic = std.mem.endsWith(u8, function.signature, ".");
    const fixed = function.signature.len - 1 - @intFromBool(variadic);
    if (arguments.len < fixed or (!variadic and arguments.len > fixed)) return ctx.fail(node, "wrong number of arguments");

    if (absoluteOperand(function.name)) |kind| return absolute(ctx, node, kind, arguments[0]);

    const values = try ctx.arena.alloc(?*c.ig_value, arguments.len);
    for (arguments, values, 0..) |source, *value, index| {
        if (index < fixed) {
            value.* = try builtin.argument(ctx, source, try typeFor(ctx, function.signature[1 + index]));
            continue;
        }
        var extra = try @import("expression.zig").rvalue(ctx, source);
        const kind = if (extra.type == types.float_type) types.double_type else ctx.types.promote(extra.type);
        extra = try @import("convert.zig").convert(ctx, source, extra, kind);
        value.* = extra.value orelse return ctx.fail(source, "a void value is passed");
    }

    const result = try typeFor(ctx, function.signature[0]);
    const ty = try ctx.irType(node, result);
    const b = ctx.function.?.builder;
    const emitted = c.ig_call_symbol(b, function.name.ptr, ty, values.ptr, values.len, c.IG_CC_C);
    const value = try ctx.check(node, emitted);
    if (variadic) try ctx.succeed(node, c.ig_call_set_variadic(b, value, @intCast(fixed)));
    if (result == types.void_type) return .{ .type = result };
    return .{ .type = result, .value = value };
}
