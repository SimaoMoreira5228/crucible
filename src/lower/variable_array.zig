const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const conversion = @import("convert.zig");

const Context = context.Context;
const Error = context.Error;

// NOTE: an array is variable when its length, or that of its elements, is only known when the program runs.
pub fn isVariable(ctx: *const Context, kind: types.Id) bool {
    const found = ctx.types.get(kind);
    return found.kind == .array and found.length != null;
}

// NOTE: the array type of `element` whose length is what `node` gives where it is declared.
pub fn declare(ctx: *Context, node: u32, element: types.Id, count: ?u64) Error!types.Id {
    const builder = ctx.function.?.builder;
    const length = if (count) |known|
        try expression.integer(ctx, node, types.long_type, @intCast(known))
    else
        try conversion.convert(ctx, node, try expression.rvalue(ctx, node), types.long_type);
    const handle = try ctx.check(node, c.ig_builder_var(builder, try ctx.irType(node, types.long_type)));
    try ctx.succeed(node, c.ig_builder_def(builder, handle, length.value));

    const index: u32 = @intCast(ctx.lengths.items.len);
    try ctx.lengths.append(ctx.arena, handle);
    return ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = count, .length = index });
}

// NOTE: the bytes a value of `kind` takes, as a `long`.
pub fn size(ctx: *Context, node: u32, kind: types.Id) Error!*c.ig_value {
    if (ctx.types.size(kind)) |known| {
        return (try expression.integer(ctx, node, types.long_type, @intCast(known))).value.?;
    }
    if (!isVariable(ctx, kind)) return ctx.fail(node, "arithmetic on an incomplete type");

    const found = ctx.types.get(kind);
    const builder = ctx.function.?.builder;
    const length = try ctx.check(node, c.ig_builder_use(builder, ctx.lengths.items[found.length.?]));
    return ctx.check(node, c.ig_mul(builder, length, try size(ctx, node, found.child), 0));
}

// NOTE: the stack is saved first, so that leaving the scope can free the array.
pub fn allocate(ctx: *Context, node: u32, kind: types.Id, alignment: u32) Error!*c.ig_value {
    const function = ctx.function.?;
    const saved = try ctx.check(node, c.ig_stack_save(function.builder));
    try function.stack_marks.append(ctx.arena, saved);
    const byte = try ctx.irType(node, types.char_type);
    const bytes = try size(ctx, node, kind);
    return ctx.check(node, c.ig_alloca(function.builder, byte, bytes, alignment));
}

// NOTE: frees what was allocated since `depth` marks were held, on the way out of the scopes that did so.
pub fn release(ctx: *Context, node: u32, depth: usize) Error!void {
    const function = ctx.function.?;
    if (function.terminated) return;
    try releaseMarks(ctx, node, function.stack_marks.items, depth);
}

pub fn releaseMarks(ctx: *Context, node: u32, stack_marks: []*c.ig_value, depth: usize) Error!void {
    if (stack_marks.len <= depth) return;
    try ctx.succeed(node, c.ig_stack_restore(ctx.function.?.builder, stack_marks[depth]));
}
