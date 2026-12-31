const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const record = @import("record.zig");
const declaration = @import("declaration.zig");
const conventions_mod = @import("callconv.zig");
const builtin = @import("builtin.zig");
const library = @import("library.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: a function's address is that of an external global with its name.
pub fn address(ctx: *Context, node: u32, symbol: context.Symbol) Error!Value {
    try ctx.referenced.put(ctx.arena, ctx.token(node).id, {});
    const byte = try ctx.irType(node, types.char_type);
    const global = try ctx.check(node, c.ig_global_new(ctx.module, symbol.storage.function.ptr, byte, 1));
    if (ctx.weak.contains(ctx.token(node).id)) {
        try ctx.succeed(node, c.ig_global_set_linkage(global, c.IG_LINKAGE_WEAK));
    }
    const value = try ctx.check(node, c.ig_global_addr(ctx.function.?.builder, global));
    return .{ .type = try ctx.types.pointer(ctx.arena, symbol.type), .value = value };
}

// NOTE: C89 lets a function be called before anything declares it, as one that returns `int`.
fn declareImplicitly(ctx: *Context, node: u32, id: Id) Error!context.Symbol {
    const kind = try ctx.types.add(ctx.arena, .{ .kind = .function, .child = types.int_type, .unprototyped = true });
    const symbol = context.Symbol{ .type = kind, .storage = .{ .function = try ctx.linkName(id, try ctx.note(node)) } };
    try ctx.declare(id, symbol);
    return symbol;
}

// NOTE: a forced inline function cannot be moved into one compiled for fewer features, as with gcc.
fn requireTarget(ctx: *Context, node: u32, callee: context.Symbol) Error!void {
    const function = ctx.function orelse return;
    if (callee.inlining != c.IG_INLINING_ALWAYS) return;
    if (callee.features & ~(function.features | ctx.features) == 0) return;
    const name = callee.storage.function;
    const message = try std.fmt.allocPrint(ctx.arena, "cannot inline '{s}' into a function without its target features", .{name});
    return ctx.fail(node, message);
}

// NOTE: only the library's own `fabs`, so neither a `static` function nor another signature by that name.
fn standardAbsolute(ctx: *Context, callee: context.Symbol) ?types.Id {
    if (callee.internal) return null;
    const kind = library.absoluteOperand(callee.storage.function) orelse return null;
    const signature = ctx.types.get(callee.type);
    const matches = signature.child == kind and signature.parameters.len == 1 and signature.parameters[0] == kind;
    return if (matches) kind else null;
}

pub fn lower(ctx: *Context, node: u32) Error!Value {
    const parts = try ctx.children(node);
    return apply(ctx, node, parts[0], parts[1..]);
}

pub fn apply(ctx: *Context, node: u32, callee: u32, operands: []const u32) Error!Value {
    const tail = ctx.tail_call;
    ctx.tail_call = false;
    var direct: ?[:0]const u8 = null;
    var indirect: ?*c.ig_value = null;
    var signature: types.Id = undefined;

    var symbol = if (ctx.tag(callee) == .identifier) ctx.symbols.get(ctx.token(callee).id) else null;
    if (symbol == null and ctx.tag(callee) == .identifier) {
        const name = ctx.token(callee).text;
        if (try builtin.call(ctx, node, name, operands)) |result| {
            if (tail) return ctx.fail(node, "musttail does not support builtin calls");
            return result;
        }
        if (library.find(name)) |found| {
            if (tail) return ctx.fail(node, "musttail does not support library calls");
            return library.call(ctx, node, found, operands);
        }
        if (!ctx.c89) {
            const message = try std.fmt.allocPrint(ctx.arena, "implicit declaration of function '{s}'", .{name});
            return ctx.fail(node, message);
        }
        symbol = try declareImplicitly(ctx, node, ctx.token(callee).id);
    }
    if (symbol != null and symbol.?.storage == .function) {
        direct = symbol.?.storage.function;
        try requireTarget(ctx, node, symbol.?);
        try ctx.referenced.put(ctx.arena, ctx.token(callee).id, {});
        signature = symbol.?.type;
        if (standardAbsolute(ctx, symbol.?)) |kind| {
            if (operands.len == 1) return library.absolute(ctx, node, kind, operands[0]);
        }
    } else {
        const pointer = try expression.rvalue(ctx, callee);
        const found = ctx.types.get(pointer.type);
        if (found.kind != .pointer or ctx.types.get(found.child).kind != .function) {
            return ctx.fail(node, "only a function can be called");
        }
        indirect = pointer.value;
        signature = found.child;
    }

    try declaration.validateConventionType(ctx, node, signature);
    const found = ctx.types.get(signature);
    const count = operands.len;
    if (!found.unprototyped and (count < found.parameters.len or (!found.variadic and count > found.parameters.len))) {
        return ctx.fail(node, "wrong number of arguments");
    }
    const arguments = try ctx.arena.alloc(?*c.ig_value, count);
    const extra = try ctx.arena.alloc(?types.Id, count);
    @memset(extra, null);
    for (operands, arguments, 0..) |part, *argument, index| {
        var value = try expression.rvalue(ctx, part);
        if (index >= found.parameters.len and ctx.isRecord(value.type)) extra[index] = value.type;
        if (index < found.parameters.len) {
            value = try expression.convert(ctx, part, value, found.parameters[index]);
        } else if (ctx.types.isInteger(value.type)) {
            var promoted = ctx.types.promote(value.type);
            const bits = ctx.types.get(promoted).bits;
            if (bits > 32 and bits < 64) promoted = types.long_type;
            value = try expression.convert(ctx, part, value, promoted);
        } else if (value.type == types.float_type) {
            value = try expression.convert(ctx, part, value, types.double_type);
        }
        argument.* = value.value orelse return ctx.fail(part, "a void value is passed");
    }

    if (tail) try validateTailCall(ctx, node, found);
    const builder = ctx.function.?.builder;
    if (ctx.check_null) {
        if (indirect) |pointer| {
            _ = try ctx.check(node, c.ig_check_null(builder, pointer, context.trap_null));
        }
    }
    const result = try ctx.irType(node, found.child);
    const tail_flag: c_int = @intFromBool(tail);
    const emitted = if (found.convention == .custom) blk: {
        const convention = try declaration.customConventionName(ctx, node, found.convention_name);
        break :blk if (direct) |name|
            c.ig_call_symbol_custom(
                builder,
                name.ptr,
                result,
                arguments.ptr,
                count,
                convention.ptr,
                tail_flag,
            )
        else
            c.ig_call_indirect_custom(
                builder,
                indirect,
                arguments.ptr,
                count,
                result,
                convention.ptr,
                tail_flag,
            );
    } else blk: {
        const cc = declaration.irConvention(found.convention) orelse
            return ctx.fail(node, "internal error: missing built-in calling convention");
        break :blk if (tail)
            (if (direct) |name|
                c.ig_call_symbol_ex(builder, name.ptr, result, arguments.ptr, count, cc, 1)
            else
                c.ig_call_indirect_ex(builder, indirect, arguments.ptr, count, result, cc, 1))
        else if (direct) |name|
            c.ig_call_symbol(builder, name.ptr, result, arguments.ptr, count, cc)
        else
            c.ig_call_indirect(builder, indirect, arguments.ptr, count, result, cc);
    };
    const value = try ctx.check(node, emitted);
    if (found.variadic or found.unprototyped) {
        const named: u32 = @intCast(if (found.unprototyped) count else found.parameters.len);
        try ctx.succeed(node, c.ig_call_set_variadic(builder, value, named));
    }
    // NOTE: struct layouts belong to the module being compiled, not to the one that only types expressions.
    if (ctx.function == ctx.scratch) return .{ .type = found.child, .value = value };
    for (0..count) |index| {
        const kind = if (index < found.parameters.len) found.parameters[index] else extra[index] orelse continue;
        if (!ctx.isRecord(kind)) continue;
        const layout = try record.layout(ctx, node, kind);
        try ctx.succeed(node, c.ig_call_set_arg_struct(builder, value, @intCast(index), layout));
    }
    if (ctx.isRecord(found.child)) {
        try ctx.succeed(node, c.ig_call_set_result_struct(builder, value, try record.layout(ctx, node, found.child)));
    }
    if (found.child == types.void_type) return .{ .type = types.void_type };
    return .{ .type = found.child, .value = value };
}

fn validateCustomTail(ctx: *Context, node: u32, found: types.Type) Error!void {
    const function = ctx.function.?;
    const target = conventions_mod.hostTarget() orelse
        return ctx.fail(node, "custom calling conventions are not supported on this target");
    const name = found.convention_name orelse
        return ctx.fail(node, "internal error: custom calling convention without a name");
    const callee = conventions_mod.find(ctx.conventions, name, target) orelse
        return ctx.fail(node, try std.fmt.allocPrint(
            ctx.arena,
            "calling convention {s} is not declared for {s}",
            .{ name, target.name() },
        ));
    const caller_preserved: []const []const u8 = switch (function.convention) {
        .c => conventions_mod.cPreserved(target),
        .preserve_none => &.{},
        .preserve_most => conventions_mod.preserveMostPreserved(target),
        .custom => blk: {
            const caller_name = function.convention_name orelse
                return ctx.fail(node, "internal error: custom calling convention without a name");
            const caller = conventions_mod.find(ctx.conventions, caller_name, target) orelse
                return ctx.fail(node, try std.fmt.allocPrint(
                    ctx.arena,
                    "calling convention {s} is not declared for {s}",
                    .{ caller_name, target.name() },
                ));
            break :blk caller.preserved;
        },
    };
    if (conventions_mod.listsOverlap(target, callee.args, caller_preserved) or
        conventions_mod.listsOverlap(target, callee.fp_args, caller_preserved))
    {
        return ctx.fail(node, "musttail call arguments use registers preserved by the calling convention");
    }
    if (found.child != types.void_type) {
        const result = ctx.types.get(found.child);
        const class: conventions_mod.RegisterClass = if (result.kind == .floating) .fpr else .gpr;
        const callee_return = conventions_mod.firstReturnRegister(callee, class) orelse
            return ctx.fail(node, "internal error: custom convention is missing a validated return register");
        const caller_return = switch (function.convention) {
            .custom => blk: {
                const caller_name = function.convention_name orelse
                    return ctx.fail(node, "internal error: custom calling convention without a name");
                const caller = conventions_mod.find(ctx.conventions, caller_name, target) orelse
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} is not declared for {s}",
                        .{ caller_name, target.name() },
                    ));
                break :blk conventions_mod.firstReturnRegister(caller, class) orelse
                    return ctx.fail(node, "internal error: custom convention is missing a validated return register");
            },
            else => conventions_mod.cReturnRegister(target, class),
        };
        if (callee_return.class != caller_return.class or callee_return.index != caller_return.index) {
            return ctx.fail(node, "musttail custom call result register must match the enclosing function");
        }
    }
}

fn validateTailCall(ctx: *Context, node: u32, found: @import("../sema/types.zig").Type) Error!void {
    const function = ctx.function.?;
    if (found.convention == .preserve_most) {
        return ctx.fail(node, "musttail does not support preserve_most calls");
    }
    if ((found.convention == .preserve_none or function.convention == .preserve_none) and
        found.convention != function.convention)
    {
        return ctx.fail(node, "musttail call convention must match the enclosing function");
    }
    if (found.convention == .custom) try validateCustomTail(ctx, node, found);
    if (found.variadic or found.unprototyped) {
        return ctx.fail(node, "musttail does not support variadic or unprototyped calls");
    }
    if (!ctx.types.same(found.child, function.result)) {
        return ctx.fail(node, "musttail call result type must match the enclosing return type");
    }
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (found.parameters) |kind| {
        const parameter = ctx.types.get(kind);
        switch (parameter.kind) {
            .boolean, .integer => {
                if (!tailIntegerWidth(parameter.bits)) return ctx.fail(node, "musttail argument width is not supported");
                int_count += 1;
                if (int_count > 8) return ctx.fail(node, "musttail supports at most eight integer arguments");
            },
            .floating => {
                if (parameter.bits != 32 and parameter.bits != 64) {
                    return ctx.fail(node, "musttail argument width is not supported");
                }
                float_count += 1;
                if (float_count > 8) return ctx.fail(node, "musttail supports at most eight floating arguments");
            },
            .pointer => {
                int_count += 1;
                if (int_count > 8) return ctx.fail(node, "musttail supports at most eight integer arguments");
            },
            else => return ctx.fail(node, "musttail arguments must be scalar"),
        }
    }
    if (found.child != types.void_type) {
        const result = ctx.types.get(found.child);
        switch (result.kind) {
            .boolean, .integer => if (!tailIntegerWidth(result.bits)) {
                return ctx.fail(node, "musttail return width is not supported");
            },
            .floating => if (result.bits != 32 and result.bits != 64) {
                return ctx.fail(node, "musttail return width is not supported");
            },
            .pointer => {},
            else => return ctx.fail(node, "musttail result must be scalar or void"),
        }
    }
}

fn tailIntegerWidth(bits: u16) bool {
    return bits == 1 or bits == 8 or bits == 16 or bits == 32 or bits == 64;
}
