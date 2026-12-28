const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const constant = @import("constant.zig");
const debug = @import("debug.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

pub fn newBlock(ctx: *Context, node: u32) Error!*c.ig_block {
    const function = ctx.function.?;
    const block = try ctx.check(node, c.ig_block_new(function.builder));
    try function.blocks.append(ctx.arena, block);
    return block;
}

pub fn allocate(ctx: *Context, node: u32, size: u64, alignment: u32) Error!*c.ig_value {
    const function = ctx.function.?;
    const current = function.current.?;
    const terminated = function.terminated;
    at(ctx, function.entry.?);
    const prologue = try debug.setPrologue(ctx, node, true);
    const byte = try ctx.irType(node, types.char_type);
    const long = try ctx.irType(node, types.long_type);
    const length = try ctx.check(node, c.ig_const_int(function.builder, long, @intCast(@max(size, 1))));
    const address = try ctx.check(node, c.ig_alloca(function.builder, byte, length, alignment));
    _ = try debug.setPrologue(ctx, node, prologue);
    at(ctx, current);
    function.terminated = terminated;
    return address;
}

pub fn jump(ctx: *Context, node: u32, target: *c.ig_block) Error!void {
    const function = ctx.function.?;
    if (function.terminated) return;
    try ctx.succeed(node, c.ig_builder_br(function.builder, target));
    function.terminated = true;
}

pub fn branch(ctx: *Context, node: u32, bit: *c.ig_value, then: *c.ig_block, otherwise: *c.ig_block) Error!void {
    const function = ctx.function.?;
    try ctx.succeed(node, c.ig_builder_brif(function.builder, bit, then, otherwise));
    function.terminated = true;
}

// NOTE: branches on the expression at `test_node`. `&&`, `||` and `!` become jumps of their own, so
// that an operand that is constant leaves the code behind it unreachable. A condition that is constant
// as a whole is one jump, however many operands it has.
pub fn branchOn(ctx: *Context, node: u32, test_node: u32, then: *c.ig_block, otherwise: *c.ig_block) Error!void {
    if (try expression.constantCondition(ctx, test_node)) |known| {
        return jump(ctx, node, if (known) then else otherwise);
    }
    const text = ctx.token(test_node).text;
    switch (ctx.tag(test_node)) {
        .binary => if (std.mem.eql(u8, text, "&&") or std.mem.eql(u8, text, "||")) {
            const parts = try ctx.children(test_node);
            const rest = try newBlock(ctx, node);
            const is_and = text[0] == '&';
            try branchOn(ctx, node, parts[0], if (is_and) rest else then, if (is_and) otherwise else rest);
            at(ctx, rest);
            return branchOn(ctx, node, parts[1], then, otherwise);
        },
        .unary => if (std.mem.eql(u8, text, "!")) {
            return branchOn(ctx, node, (try ctx.children(test_node))[0], otherwise, then);
        },
        else => {},
    }
    try branch(ctx, node, try expression.condition(ctx, test_node), then, otherwise);
}

pub fn at(ctx: *Context, block: *c.ig_block) void {
    const function = ctx.function.?;
    c.ig_builder_at(function.builder, block);
    function.current = block;
    function.terminated = false;
}

// NOTE: a value chosen by control flow travels through a variable, which SSA construction turns into a
// block parameter.
pub fn shortCircuit(ctx: *Context, node: u32, parts: []const u32) Error!Value {
    const builder = ctx.function.?.builder;
    const is_and = ctx.token(node).text[0] == '&';
    const result = try ctx.check(node, c.ig_builder_var(builder, try ctx.irType(node, types.int_type)));
    const first = try expression.integer(ctx, node, types.int_type, @intFromBool(!is_and));
    try ctx.succeed(node, c.ig_builder_def(builder, result, first.value));

    const rest = try newBlock(ctx, node);
    const done = try newBlock(ctx, node);
    try branchOn(ctx, node, parts[0], if (is_and) rest else done, if (is_and) done else rest);

    at(ctx, rest);
    const right = try expression.condition(ctx, parts[1]);
    const widened = try ctx.check(node, c.ig_zext(builder, right, try ctx.irType(node, types.int_type)));
    try ctx.succeed(node, c.ig_builder_def(builder, result, widened));
    try jump(ctx, node, done);

    at(ctx, done);
    return .{ .type = types.int_type, .value = try ctx.check(node, c.ig_builder_use(builder, result)) };
}

// NOTE: a null pointer constant takes the type of the other arm, and otherwise `void *` wins.
fn pointerArms(ctx: *Context, first: types.Id, first_node: u32, second: types.Id, second_node: u32) Error!types.Id {
    const a = ctx.types.get(first);
    if (a.kind != .pointer or try isNull(ctx, first_node)) return second;
    if (try isNull(ctx, second_node)) return first;
    return if (ctx.types.get(a.child).kind == .void) first else second;
}

fn isNull(ctx: *Context, node: u32) Error!bool {
    if (ctx.tag(node) == .cast) return isNull(ctx, (try ctx.children(node))[1]);
    const found = constant.evaluate(ctx, node) catch |err| switch (err) {
        error.CompileFailed => return false,
        else => return err,
    };
    return found.value == 0;
}

pub fn select(ctx: *Context, node: u32, parts: []const u32) Error!Value {
    const builder = ctx.function.?.builder;
    const then = try newBlock(ctx, node);
    const otherwise = try newBlock(ctx, node);
    const done = try newBlock(ctx, node);
    try branchOn(ctx, node, parts[0], then, otherwise);

    at(ctx, then);
    const first = try expression.rvalue(ctx, parts[1]);
    // NOTE: the type depends on both arms, so the first is converted once the second is known.
    const then_end = try newBlock(ctx, node);
    try jump(ctx, node, then_end);

    at(ctx, otherwise);
    const second = try expression.rvalue(ctx, parts[2]);
    var kind = first.type;
    if (ctx.types.isArithmetic(first.type) and ctx.types.isArithmetic(second.type)) {
        kind = ctx.types.common(first.type, second.type);
    } else if (ctx.types.get(first.type).kind == .complex or ctx.types.get(second.type).kind == .complex) {
        kind = ctx.types.common(first.type, second.type);
    } else if (ctx.types.get(second.type).kind == .pointer) {
        kind = try pointerArms(ctx, first.type, parts[1], second.type, parts[2]);
    }
    const result = if (kind == types.void_type)
        null
    else
        try ctx.check(node, c.ig_builder_var(builder, try ctx.irType(node, kind)));
    if (result) |variable| {
        try ctx.succeed(node, c.ig_builder_def(builder, variable, (try expression.convert(ctx, node, second, kind)).value));
    }
    try jump(ctx, node, done);

    at(ctx, then_end);
    if (result) |variable| {
        try ctx.succeed(node, c.ig_builder_def(builder, variable, (try expression.convert(ctx, node, first, kind)).value));
    }
    try jump(ctx, node, done);

    at(ctx, done);
    if (result) |variable| return .{ .type = kind, .value = try ctx.check(node, c.ig_builder_use(builder, variable)) };
    return .{ .type = types.void_type };
}
