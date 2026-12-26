const std = @import("std");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
const literal = @import("literal.zig");
const record = @import("record.zig");
const expression = @import("expression.zig");

const Context = context.Context;
const Error = context.Error;

pub const Constant = struct {
    value: i64,
    type: types.Id,
};

pub fn fit(ctx: *const Context, type_id: types.Id, value: i64) i64 {
    const found = ctx.types.get(type_id);
    if (found.kind == .boolean) return @intFromBool(value != 0);
    if (found.bits == 0 or found.bits >= 64) return value;
    const shift: u6 = @intCast(64 - found.bits);
    const high = value << shift;
    if (found.signed) return high >> shift;
    return @bitCast(@as(u64, @bitCast(high)) >> shift);
}

pub fn staticAssert(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const condition = try evaluate(ctx, parts[0]);
    if (condition.value == 0) return ctx.fail(node, "static assertion failed");
}

pub fn evaluate(ctx: *Context, node: u32) Error!Constant {
    switch (ctx.tag(node)) {
        .number, .character => return literal.integer(ctx, node),
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse {
                const text = ctx.token(node).text;
                const truth = std.mem.eql(u8, text, "true");
                if (!truth and !std.mem.eql(u8, text, "false")) return ctx.undeclared(node);
                return .{ .value = @intFromBool(truth), .type = types.bool_type };
            };
            if (symbol.storage != .constant) return ctx.fail(node, "not a constant expression");
            return .{ .value = symbol.storage.constant, .type = ctx.types.promote(symbol.type) };
        },
        .size_of, .align_of => {
            const operand = (try ctx.children(node))[0];
            const named = ctx.tag(operand) == .type_name;
            const kind = if (named) try declaration.typeName(ctx, operand) else try expression.typeOf(ctx, operand);
            // NOTE: as gcc has it, `void` and a function type have a size of one.
            const found = ctx.types.get(kind).kind;
            const size = ctx.types.size(kind) orelse
                if (found == .void or found == .function) 1 else return ctx.fail(node, "incomplete type");
            const value = if (ctx.tag(node) == .size_of) size else ctx.types.alignment(kind);
            return .{ .value = @intCast(value), .type = types.unsigned_long };
        },
        .cast => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            if (!ctx.types.isInteger(kind)) return ctx.fail(node, "not an integer constant expression");
            return .{ .value = fit(ctx, kind, (try evaluate(ctx, parts[1])).value), .type = kind };
        },
        .unary => {
            const operand = try evaluate(ctx, (try ctx.children(node))[0]);
            const kind = ctx.types.promote(operand.type);
            const text = ctx.token(node).text;
            if (std.mem.eql(u8, text, "-")) return .{ .value = fit(ctx, kind, 0 -% operand.value), .type = kind };
            if (std.mem.eql(u8, text, "~")) return .{ .value = fit(ctx, kind, ~operand.value), .type = kind };
            if (std.mem.eql(u8, text, "+")) return .{ .value = operand.value, .type = kind };
            if (std.mem.eql(u8, text, "!")) return .{ .value = @intFromBool(operand.value == 0), .type = types.int_type };
            return ctx.fail(node, "not a constant expression");
        },
        .conditional => {
            const parts = try ctx.children(node);
            const condition = try evaluate(ctx, parts[0]);
            if (parts.len != 3) return ctx.fail(node, "not a constant expression");
            try validateUnevaluatedBindings(ctx, if (condition.value != 0) parts[2] else parts[1]);
            return evaluate(ctx, if (condition.value != 0) parts[1] else parts[2]);
        },
        .binary => return binary(ctx, node),
        .generic => return evaluate(ctx, try expression.generic(ctx, node)),
        .types_compatible => {
            const parts = try ctx.children(node);
            const left = try declaration.typeName(ctx, parts[0]);
            const right = try declaration.typeName(ctx, parts[1]);
            return .{
                .value = @intFromBool(ctx.types.same(ctx.types.plain(left), ctx.types.plain(right))),
                .type = types.int_type,
            };
        },
        .call => {
            const chosen = try chosenExpression(ctx, node) orelse return ctx.fail(node, "not a constant expression");
            return evaluate(ctx, chosen);
        },
        .offset_of => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            return .{ .value = @intCast((try offsetOf(ctx, kind, parts[1])).offset), .type = types.unsigned_long };
        },
        else => return ctx.fail(node, "not a constant expression"),
    }
}

fn validateUnevaluatedBindings(ctx: *Context, node: u32) Error!void {
    switch (ctx.tag(node)) {
        .identifier => {
            const name = ctx.token(node).text;
            if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false") or
                std.mem.eql(u8, name, "nullptr"))
            {
                return;
            }
            if (ctx.function != null and
                (std.mem.eql(u8, name, "__func__") or std.mem.eql(u8, name, "__FUNCTION__") or
                    std.mem.eql(u8, name, "__PRETTY_FUNCTION__")))
            {
                return;
            }
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse return ctx.undeclared(node);
            if (symbol.storage == .type_name) return ctx.fail(node, "a type name is not an expression");
            if (symbol.storage != .constant) return ctx.fail(node, "not a constant expression");
        },
        .call, .member_access, .index => return ctx.fail(node, "not a constant expression"),
        .cast => {
            const parts = try ctx.children(node);
            _ = try declaration.typeName(ctx, parts[0]);
            try validateUnevaluatedBindings(ctx, parts[1]);
        },
        .size_of, .align_of => {
            const operand = (try ctx.children(node))[0];
            if (ctx.tag(operand) == .type_name) {
                _ = try declaration.typeName(ctx, operand);
            } else {
                _ = try expression.typeOf(ctx, operand);
            }
        },
        .generic => {
            const selected = try expression.generic(ctx, node);
            try validateUnevaluatedBindings(ctx, selected);
        },
        .types_compatible => {
            const parts = try ctx.children(node);
            _ = try declaration.typeName(ctx, parts[0]);
            _ = try declaration.typeName(ctx, parts[1]);
        },
        .offset_of => {
            const parts = try ctx.children(node);
            try validateUnevaluatedBindings(ctx, parts[0]);
            try validateOffsetBindings(ctx, parts[1]);
        },
        .statement_expression => return ctx.fail(node, "cannot validate an unevaluated statement expression"),
        else => {
            for (try ctx.children(node)) |child| try validateUnevaluatedBindings(ctx, child);
        },
    }
}

fn validateOffsetBindings(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    switch (ctx.tag(node)) {
        .identifier => {},
        .member_access => try validateOffsetBindings(ctx, parts[0]),
        .index => {
            try validateOffsetBindings(ctx, parts[0]);
            try validateUnevaluatedBindings(ctx, parts[1]);
        },
        else => return ctx.fail(node, "unsupported member designator"),
    }
}

const Designated = struct {
    type: types.Id,
    offset: u64,
};

// NOTE: null unless `node` calls `__builtin_choose_expr`, which stands for one of its two operands.
pub fn chosenExpression(ctx: *Context, node: u32) Error!?u32 {
    const parts = try ctx.children(node);
    if (parts.len != 4 or ctx.tag(parts[0]) != .identifier) return null;
    if (!std.mem.eql(u8, ctx.token(parts[0]).text, "__builtin_choose_expr")) return null;
    return if ((try evaluate(ctx, parts[1])).value != 0) parts[2] else parts[3];
}

// NOTE: the member designator of `__builtin_offsetof`, which parses as an expression.
fn offsetOf(ctx: *Context, base: types.Id, node: u32) Error!Designated {
    const parts = try ctx.children(node);
    var found = Designated{ .type = base, .offset = 0 };
    var name = node;
    switch (ctx.tag(node)) {
        .identifier => {},
        .member_access => {
            found = try offsetOf(ctx, base, parts[0]);
            name = parts[1];
        },
        .index => {
            found = try offsetOf(ctx, base, parts[0]);
            const element = ctx.types.get(found.type).child;
            const stride = ctx.types.size(element) orelse return ctx.fail(node, "incomplete type");
            const index: u64 = @bitCast((try evaluate(ctx, parts[1])).value);
            return .{ .type = element, .offset = found.offset +% index *% stride };
        },
        else => return ctx.fail(node, "unsupported member designator"),
    }
    const holder = ctx.types.get(found.type).record orelse return ctx.fail(node, "only a struct or union has members");
    const member = record.find(ctx, holder, ctx.token(name).id) orelse return ctx.fail(node, "no such member");
    return .{ .type = member.type, .offset = found.offset + member.offset };
}

pub fn floating(ctx: *Context, node: u32) Error!f64 {
    switch (ctx.tag(node)) {
        .number => if (literal.isFloating(ctx.token(node).text)) return (try literal.float(ctx, node)).value,
        .unary => {
            const operand = (try ctx.children(node))[0];
            const text = ctx.token(node).text;
            if (std.mem.eql(u8, text, "-")) return -try floating(ctx, operand);
            if (std.mem.eql(u8, text, "+")) return floating(ctx, operand);
        },
        .binary => {
            const parts = try ctx.children(node);
            const text = ctx.token(node).text;
            if (text.len == 1 and std.mem.findScalar(u8, "+-*/", text[0]) != null) {
                const left = try floating(ctx, parts[0]);
                const right = try floating(ctx, parts[1]);
                return switch (text[0]) {
                    '+' => left + right,
                    '-' => left - right,
                    '*' => left * right,
                    else => left / right,
                };
            }
        },
        .cast => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            if (ctx.types.isFloating(kind)) {
                const value = try floating(ctx, parts[1]);
                return if (kind == types.float_type) @as(f32, @floatCast(value)) else value;
            }
        },
        else => {},
    }
    const found = try evaluate(ctx, node);
    if (ctx.types.get(found.type).signed) return @floatFromInt(found.value);
    return @floatFromInt(@as(u64, @bitCast(found.value)));
}

fn binary(ctx: *Context, node: u32) Error!Constant {
    const parts = try ctx.children(node);
    const left = try evaluate(ctx, parts[0]);
    const text = ctx.token(node).text;
    const truth = struct {
        fn of(value: bool) Constant {
            return .{ .value = @intFromBool(value), .type = types.int_type };
        }
    }.of;
    if (std.mem.eql(u8, text, "&&")) {
        if (left.value == 0) {
            try validateUnevaluatedBindings(ctx, parts[1]);
            return truth(false);
        }
        return truth((try evaluate(ctx, parts[1])).value != 0);
    }
    if (std.mem.eql(u8, text, "||")) {
        if (left.value != 0) {
            try validateUnevaluatedBindings(ctx, parts[1]);
            return truth(true);
        }
        return truth((try evaluate(ctx, parts[1])).value != 0);
    }

    const right = try evaluate(ctx, parts[1]);
    const shifting = std.mem.eql(u8, text, "<<") or std.mem.eql(u8, text, ">>");
    const kind = if (shifting) ctx.types.promote(left.type) else ctx.types.common(left.type, right.type);
    const signed = ctx.types.get(kind).signed;
    const a = fit(ctx, kind, left.value);
    const b = if (shifting) right.value else fit(ctx, kind, right.value);
    const ua: u64 = @bitCast(a);
    const ub: u64 = @bitCast(b);

    if (std.mem.eql(u8, text, "==")) return truth(a == b);
    if (std.mem.eql(u8, text, "!=")) return truth(a != b);
    if (std.mem.eql(u8, text, "<")) return truth(if (signed) a < b else ua < ub);
    if (std.mem.eql(u8, text, ">")) return truth(if (signed) a > b else ua > ub);
    if (std.mem.eql(u8, text, "<=")) return truth(if (signed) a <= b else ua <= ub);
    if (std.mem.eql(u8, text, ">=")) return truth(if (signed) a >= b else ua >= ub);

    var value: i64 = 0;
    if (std.mem.eql(u8, text, "<<")) {
        value = a << @truncate(ub);
    } else if (std.mem.eql(u8, text, ">>")) {
        value = if (signed) a >> @truncate(ub) else @bitCast(ua >> @truncate(ub));
    } else switch (text[0]) {
        '+' => value = a +% b,
        '-' => value = a -% b,
        '*' => value = a *% b,
        '&' => value = a & b,
        '|' => value = a | b,
        '^' => value = a ^ b,
        '/', '%' => {
            if (b == 0) return ctx.fail(node, "division by zero in a constant expression");
            const quotient = text[0] == '/';
            if (!signed) {
                value = @bitCast(if (quotient) ua / ub else ua % ub);
            } else if (b == -1) {
                value = if (quotient) 0 -% a else 0;
            } else {
                value = if (quotient) @divTrunc(a, b) else @rem(a, b);
            }
        },
        else => return ctx.fail(node, "not a constant expression"),
    }
    return .{ .value = fit(ctx, kind, value), .type = kind };
}
