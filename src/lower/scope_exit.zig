const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const control = @import("control.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: what leaving a scope has to undo, in the order it was set up.
pub const Exit = union(enum) {
    // NOTE: the stack as it was before a variable length array.
    stack: *c.ig_value,
    cleanup: Cleanup,

    fn identity(self: Exit) *c.ig_value {
        return switch (self) {
            .stack => |saved| saved,
            .cleanup => |found| found.address,
        };
    }
};

pub const Cleanup = struct {
    function: [:0]const u8,
    result: types.Id,
    address: *c.ig_value,
};

pub fn declareCleanup(ctx: *Context, node: u32, token: u32, address: *c.ig_value) Error!void {
    const id = ctx.tokens[token].id;
    const symbol = ctx.symbols.get(id) orelse return ctx.fail(node, "cleanup needs a declared function");
    if (symbol.storage != .function) return ctx.fail(node, "cleanup needs a function");

    const signature = ctx.types.get(symbol.type);
    if (signature.convention != .c or signature.variadic) {
        return ctx.fail(node, "cleanup needs a plain C function");
    }
    if (!signature.unprototyped) {
        if (signature.parameters.len != 1 or ctx.types.get(signature.parameters[0]).kind != .pointer) {
            return ctx.fail(node, "a cleanup function takes one pointer");
        }
    }
    if (ctx.isRecord(signature.child)) {
        return ctx.fail(node, "a cleanup function cannot return a structure or union");
    }

    try ctx.referenced.put(ctx.arena, id, {});
    try ctx.function.?.exits.append(ctx.arena, .{ .cleanup = .{
        .function = symbol.storage.function,
        .result = signature.child,
        .address = address,
    } });
}

// NOTE: undoes everything set up since `depth`, on the way out of the scopes that did it.
pub fn release(ctx: *Context, node: u32, depth: usize) Error!void {
    const function = ctx.function.?;
    if (function.terminated) return;
    try releaseFrom(ctx, node, function.exits.items, depth);
}

pub fn releaseFrom(ctx: *Context, node: u32, exits: []const Exit, depth: usize) Error!void {
    var index = exits.len;
    while (index > depth) {
        index -= 1;
        switch (exits[index]) {
            .stack => |saved| try ctx.succeed(node, c.ig_stack_restore(ctx.function.?.builder, saved)),
            .cleanup => |found| try call(ctx, node, found),
        }
    }
}

// NOTE: a return frees the stack by itself, so only the cleanup functions are left to run.
pub fn returnCleanups(ctx: *Context, node: u32) Error!void {
    const exits = ctx.function.?.exits.items;
    var index = exits.len;
    while (index > 0) {
        index -= 1;
        if (exits[index] == .cleanup) try call(ctx, node, exits[index].cleanup);
    }
}

pub fn hasCleanups(exits: []const Exit, depth: usize) bool {
    for (exits[depth..]) |exit| {
        if (exit == .cleanup) return true;
    }
    return false;
}

pub fn isPrefix(prefix: []const Exit, exits: []const Exit) bool {
    if (prefix.len > exits.len) return false;
    for (prefix, exits[0..prefix.len]) |expected, found| {
        if (expected.identity() != found.identity()) return false;
    }
    return true;
}

// NOTE: a structure value is an address, which a cleanup function may write through before it is read.
pub fn preserve(ctx: *Context, node: u32, value: Value) Error!Value {
    if (value.value == null or !ctx.isRecord(value.type)) return value;

    const size = ctx.types.size(value.type).?;
    const copy = try control.allocate(ctx, node, size, ctx.types.alignment(value.type));
    try expression.memory(ctx, node, "memcpy", copy, value.value.?, size);
    return .{ .type = value.type, .value = copy };
}

fn call(ctx: *Context, node: u32, cleanup: Cleanup) Error!void {
    var arguments = [_]?*c.ig_value{cleanup.address};
    const result = try ctx.irType(node, cleanup.result);
    _ = try ctx.check(node, c.ig_call_symbol(
        ctx.function.?.builder,
        cleanup.function.ptr,
        result,
        &arguments,
        arguments.len,
        c.IG_CC_C,
    ));
}
