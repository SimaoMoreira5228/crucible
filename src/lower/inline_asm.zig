const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const convert = @import("convert.zig");
const literal = @import("literal.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

const Operands = struct {
    outputs: std.ArrayList([*c]const u8) = .empty,
    output_types: std.ArrayList(?*c.ig_type) = .empty,
    places: std.ArrayList(Place) = .empty,
    inputs: std.ArrayList([*c]const u8) = .empty,
    input_values: std.ArrayList(?*c.ig_value) = .empty,
    // NOTE: the values that `+` outputs start from. They come last, so that `%N` counts as GCC does.
    carried: std.ArrayList(u32) = .empty,
    carried_values: std.ArrayList(?*c.ig_value) = .empty,
};

const Body = struct {
    template: []const u8,
    clobbers: []const [*c]const u8,
};

pub fn statement(ctx: *Context, node: u32) Error!void {
    const body = try read(ctx, node);
    var operands = Operands{};
    for (try ctx.children(node)) |operand| {
        if (ctx.tag(operand) == .asm_output) {
            try output(ctx, operand, &operands);
        } else {
            try input(ctx, operand, &operands);
        }
    }

    for (operands.carried.items, operands.carried_values.items) |index, value| {
        const tie = try std.fmt.allocPrintSentinel(ctx.arena, "{d}", .{index}, 0);
        try operands.inputs.append(ctx.arena, tie.ptr);
        try operands.input_values.append(ctx.arena, value);
    }

    const b = ctx.function.?.builder;
    const template = try ctx.arena.dupeSentinel(u8, body.template, 0);
    const result = try ctx.check(node, c.ig_asm(
        b,
        template.ptr,
        operands.outputs.items.ptr,
        operands.output_types.items.ptr,
        operands.outputs.items.len,
        operands.inputs.items.ptr,
        operands.input_values.items.ptr,
        operands.inputs.items.len,
        body.clobbers.ptr,
        body.clobbers.len,
    ));

    const count = operands.places.items.len;
    for (operands.places.items, 0..) |place, index| {
        const value = if (count == 1) result else try ctx.check(node, c.ig_extract(b, result, @intCast(index)));
        _ = try expression.write(ctx, node, place, .{ .type = place.type, .value = value });
    }
}

// NOTE: the template and the clobbers, which the tree does not hold.
fn read(ctx: *Context, node: u32) Error!Body {
    var index = ctx.tree.nodes.items(.token)[node] + 1;
    while (index < ctx.tokens.len and !ctx.tokens[index].is(.l_paren)) : (index += 1) {
        if (std.mem.eql(u8, ctx.tokens[index].text, "goto")) return ctx.fail(node, "asm goto is not supported yet");
    }
    index += 1;

    const first = try literal.stringAt(ctx, node, index);
    while (index < ctx.tokens.len and ctx.tokens[index].kind == .string) index += 1;

    var clobbers: std.ArrayList([*c]const u8) = .empty;
    var section: u8 = 0;
    var depth: u32 = 0;
    while (index < ctx.tokens.len) : (index += 1) {
        const token = ctx.tokens[index];
        if (token.is(.l_paren)) {
            depth += 1;
        } else if (token.is(.r_paren)) {
            if (depth == 0) break;
            depth -= 1;
        } else if (depth == 0 and token.is(.colon)) {
            section += 1;
        } else if (depth == 0 and token.is(.colon_colon)) {
            section +|= 2;
        } else if (section == 3 and token.kind == .string) {
            const name = try literal.stringAt(ctx, node, index);
            try clobbers.append(ctx.arena, @ptrCast(name.bytes.ptr));
        }
    }

    var template = first.bytes[0 .. first.bytes.len - 1];
    // NOTE: a statement without operands is basic `asm`, where `%` is only a character.
    if (section == 0) {
        template = try std.mem.replaceOwned(u8, ctx.arena, template, "%", "%%");
    } else {
        template = try attDialect(ctx.arena, template);
    }
    return .{ .template = template, .clobbers = clobbers.items };
}

// NOTE: `{att|intel}` keeps its first choice, and `%{`, `%|` and `%}` are the characters themselves.
fn attDialect(arena: std.mem.Allocator, template: []const u8) Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var choosing = false;
    var skipping = false;
    var index: usize = 0;
    while (index < template.len) : (index += 1) {
        var byte = template[index];
        const escaped = byte == '%' and index + 1 < template.len;
        if (escaped and std.mem.findScalar(u8, "{|}", template[index + 1]) != null) {
            index += 1;
            byte = template[index];
        } else if (byte == '{' and !choosing) {
            choosing = true;
            continue;
        } else if (byte == '|' and choosing) {
            skipping = true;
            continue;
        } else if (byte == '}' and choosing) {
            choosing = false;
            skipping = false;
            continue;
        } else if (escaped and template[index + 1] == '%') {
            index += 1;
            if (!skipping) try result.appendSlice(arena, "%%");
            continue;
        }
        if (!skipping) try result.append(arena, byte);
    }
    return result.items;
}

fn constraintOf(ctx: *Context, operand: u32) Error![]const u8 {
    const text = try literal.stringAt(ctx, operand, ctx.tree.nodes.items(.token)[operand]);
    return text.bytes[0 .. text.bytes.len - 1];
}

fn output(ctx: *Context, operand: u32, operands: *Operands) Error!void {
    const constraint = try constraintOf(ctx, operand);
    if (constraint.len == 0 or (constraint[0] != '=' and constraint[0] != '+')) {
        return ctx.fail(operand, "an asm output constraint starts with = or +");
    }

    const place = try expression.lvalue(ctx, (try ctx.children(operand))[0]);
    if (constraint[0] == '+') {
        const current = try expression.read(ctx, operand, place);
        try operands.carried.append(ctx.arena, @intCast(operands.places.items.len));
        try operands.carried_values.append(ctx.arena, current.value);
    }

    const written = try std.fmt.allocPrintSentinel(ctx.arena, "={s}", .{constraint[1..]}, 0);
    try operands.outputs.append(ctx.arena, written.ptr);
    try operands.output_types.append(ctx.arena, try ctx.irType(operand, place.type));
    try operands.places.append(ctx.arena, place);
}

fn input(ctx: *Context, operand: u32, operands: *Operands) Error!void {
    const constraint = try constraintOf(ctx, operand);
    const expr = (try ctx.children(operand))[0];

    // NOTE: a memory operand is passed as its address, which keeps the object in memory.
    const value: ?*c.ig_value = if (std.mem.indexOfScalar(u8, constraint, 'm') != null) blk: {
        const place = try expression.lvalue(ctx, expr);
        break :blk switch (place.target) {
            .address => |address| address,
            .variable => return ctx.fail(operand, "a memory operand of asm needs an object in memory"),
        };
    } else blk: {
        var given = try expression.rvalue(ctx, expr);
        const tied = std.fmt.parseInt(usize, constraint, 10) catch break :blk given.value;
        if (tied >= operands.places.items.len) return ctx.fail(operand, "no such operand");
        given = try convert.convert(ctx, operand, given, operands.places.items[tied].type);
        break :blk given.value;
    };

    const written = try ctx.arena.dupeSentinel(u8, constraint, 0);
    try operands.inputs.append(ctx.arena, written.ptr);
    try operands.input_values.append(ctx.arena, value);
}
