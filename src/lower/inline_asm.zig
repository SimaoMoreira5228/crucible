const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const expression = @import("expression.zig");
const convert = @import("convert.zig");
const literal = @import("literal.zig");
const constant = @import("constant.zig");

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
    // NOTE: the values that `+` outputs start from. They come last, so that they take no `%N`.
    carried: std.ArrayList(u32) = .empty,
    carried_values: std.ArrayList(?*c.ig_value) = .empty,
    // NOTE: the operands as `%N` counts them in the source.
    numbered: std.ArrayList(Operand) = .empty,
};

// NOTE: a memory output is passed to INGOT as an input, its address, which moves it. An immediate
// is not passed at all: its value is written into the template.
const Operand = struct {
    name: []const u8,
    index: u32 = 0,
    input: bool = true,
    immediate: ?i128 = null,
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

    const template = if (operands.numbered.items.len == 0)
        body.template
    else
        try renumber(ctx, node, body.template, &operands);

    for (operands.carried.items, operands.carried_values.items) |index, value| {
        const tie = try std.fmt.allocPrintSentinel(ctx.arena, "{d}", .{index}, 0);
        try operands.inputs.append(ctx.arena, tie.ptr);
        try operands.input_values.append(ctx.arena, value);
    }

    const b = ctx.function.?.builder;
    const terminated = try ctx.arena.dupeSentinel(u8, template, 0);
    const result = try ctx.check(node, c.ig_asm(
        b,
        terminated.ptr,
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

// NOTE: whether the node has the address of its operand, the one before it, taken.
pub fn takesAddress(ctx: *Context, node: u32) Error!bool {
    return switch (ctx.tag(node)) {
        .unary => std.mem.eql(u8, ctx.token(node).text, "&"),
        .asm_output, .asm_input => isMemory(try constraintOf(ctx, node)),
        else => false,
    };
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

// NOTE: a constraint that also allows a register is given one, and takes the value itself.
fn isMemory(constraint: []const u8) bool {
    return std.mem.findScalar(u8, constraint, 'm') != null and std.mem.findAny(u8, constraint, "rqgQRabcdSD") == null;
}

// NOTE: a constraint that allows only a constant, among them x86's ranged `I` to `O`.
fn isImmediate(constraint: []const u8) bool {
    if (constraint.len == 0) return false;
    for (constraint) |letter| if (std.mem.findScalar(u8, "inIJKLMNOe", letter) == null) return false;
    return true;
}

fn constantOf(ctx: *Context, operand: u32) Error!i128 {
    const expr = (try ctx.children(operand))[0];
    const found = try constant.evaluate(ctx, expr);
    const value = constant.fit(ctx, found.type, found.value);
    if (ctx.types.get(found.type).signed) return value;
    return @as(u64, @bitCast(value));
}

// NOTE: the `name` of `[name] "constraint" (value)`.
fn nameOf(ctx: *Context, operand: u32) []const u8 {
    const constraint = ctx.tree.nodes.items(.token)[operand];
    if (!ctx.tokens[constraint - 1].is(.r_bracket)) return "";
    return ctx.tokens[constraint - 2].text;
}

fn numberOf(operands: *const Operands, operand: Operand) usize {
    return if (operand.input) operands.outputs.items.len + operand.index else operand.index;
}

// NOTE: `%N` and `%[name]`, with any modifier, as INGOT numbers the operands.
fn renumber(ctx: *Context, node: u32, template: []const u8, operands: *const Operands) Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        const start = result.items.len;
        try result.append(ctx.arena, byte);
        index += 1;
        if (byte != '%' or index >= template.len) continue;
        if (template[index] == '%') {
            try result.append(ctx.arena, '%');
            index += 1;
            continue;
        }
        var modifier: u8 = 0;
        if (std.ascii.isAlphabetic(template[index])) {
            modifier = template[index];
            try result.append(ctx.arena, modifier);
            index += 1;
        }
        var end = index;
        const found: Operand = if (end < template.len and template[end] == '[') found: {
            end = std.mem.findScalarPos(u8, template, end, ']') orelse return ctx.fail(node, "no such operand");
            const name = template[index + 1 .. end];
            end += 1;
            for (operands.numbered.items) |operand| {
                if (std.mem.eql(u8, operand.name, name)) break :found operand;
            }
            return ctx.fail(node, "no such operand");
        } else found: {
            while (end < template.len and std.ascii.isDigit(template[end])) end += 1;
            if (end == index) continue;
            const number = std.fmt.parseInt(usize, template[index..end], 10) catch
                return ctx.fail(node, "no such operand");
            if (number >= operands.numbered.items.len) return ctx.fail(node, "no such operand");
            break :found operands.numbered.items[number];
        };
        index = end;
        if (found.immediate) |value| {
            result.shrinkRetainingCapacity(start);
            // NOTE: `%c` gives the bare constant and `%n` its negation.
            if (modifier != 'c' and modifier != 'n') try result.append(ctx.arena, '$');
            try result.print(ctx.arena, "{d}", .{if (modifier == 'n') -value else value});
        } else {
            try result.print(ctx.arena, "{d}", .{numberOf(operands, found)});
        }
    }
    return result.items;
}

fn addressOf(ctx: *Context, operand: u32) Error!?*c.ig_value {
    const place = try expression.lvalue(ctx, (try ctx.children(operand))[0]);
    return switch (place.target) {
        .address => |address| address,
        .variable => ctx.fail(operand, "a memory operand of asm needs an object in memory"),
    };
}

fn addInput(ctx: *Context, operand: u32, operands: *Operands, constraint: []const u8, value: ?*c.ig_value) Error!void {
    try operands.numbered.append(ctx.arena, .{
        .name = nameOf(ctx, operand),
        .index = @intCast(operands.inputs.items.len),
        .input = true,
    });
    const written = try ctx.arena.dupeSentinel(u8, constraint, 0);
    try operands.inputs.append(ctx.arena, written.ptr);
    try operands.input_values.append(ctx.arena, value);
}

fn output(ctx: *Context, operand: u32, operands: *Operands) Error!void {
    const constraint = try constraintOf(ctx, operand);
    if (constraint.len == 0 or (constraint[0] != '=' and constraint[0] != '+')) {
        return ctx.fail(operand, "an asm output constraint starts with = or +");
    }
    if (isMemory(constraint)) return addInput(ctx, operand, operands, "m", try addressOf(ctx, operand));

    const place = try expression.lvalue(ctx, (try ctx.children(operand))[0]);
    const index: u32 = @intCast(operands.places.items.len);
    if (constraint[0] == '+') {
        const current = try expression.read(ctx, operand, place);
        try operands.carried.append(ctx.arena, index);
        try operands.carried_values.append(ctx.arena, current.value);
    }

    try operands.numbered.append(ctx.arena, .{ .name = nameOf(ctx, operand), .index = index, .input = false });
    const written = try std.fmt.allocPrintSentinel(ctx.arena, "={s}", .{constraint[1..]}, 0);
    try operands.outputs.append(ctx.arena, written.ptr);
    try operands.output_types.append(ctx.arena, try ctx.irType(operand, place.type));
    try operands.places.append(ctx.arena, place);
}

fn input(ctx: *Context, operand: u32, operands: *Operands) Error!void {
    var constraint = try constraintOf(ctx, operand);
    const expr = (try ctx.children(operand))[0];
    if (isMemory(constraint)) return addInput(ctx, operand, operands, "m", try addressOf(ctx, operand));
    if (isImmediate(constraint)) {
        const value = try constantOf(ctx, operand);
        return operands.numbered.append(ctx.arena, .{ .name = nameOf(ctx, operand), .immediate = value });
    }

    var given = try expression.rvalue(ctx, expr);
    if (std.fmt.parseInt(usize, constraint, 10)) |tied| {
        if (tied >= operands.numbered.items.len or operands.numbered.items[tied].input) {
            return ctx.fail(operand, "no such operand");
        }
        const index = operands.numbered.items[tied].index;
        given = try convert.convert(ctx, operand, given, operands.places.items[index].type);
        constraint = try std.fmt.allocPrint(ctx.arena, "{d}", .{index});
    } else |_| {}
    try addInput(ctx, operand, operands, constraint, given.value);
}
