const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");
const declaration = @import("declaration.zig");
const expression = @import("expression.zig");
const literal = @import("literal.zig");
const record = @import("record.zig");
const global = @import("global.zig");

const Context = context.Context;
const Error = context.Error;

// NOTE: an address constant, which without a symbol is just a number.
pub const Address = struct {
    symbol: ?[:0]const u8 = null,
    addend: i128 = 0,
    // NOTE: the type of the expression, or of the object for the address of an lvalue.
    type: types.Id,
};

fn pointerTo(ctx: *Context, object: Address) Error!Address {
    var result = object;
    result.type = try ctx.types.pointer(ctx.arena, object.type);
    return result;
}

// NOTE: arrays and functions stand for their addresses.
fn decay(ctx: *Context, object: Address) Error!Address {
    const found = ctx.types.get(object.type);
    var result = object;
    if (found.kind == .array) {
        result.type = try ctx.types.pointer(ctx.arena, found.child);
        return result;
    }
    return pointerTo(ctx, object);
}

pub fn evaluate(ctx: *Context, node: u32) Error!Address {
    switch (ctx.tag(node)) {
        .string, .index, .member_access, .compound_literal => return decay(ctx, try lvalueAddress(ctx, node)),
        .identifier => {
            if (ctx.symbols.get(ctx.token(node).id)) |symbol| {
                if (symbol.storage != .constant) return decay(ctx, try lvalueAddress(ctx, node));
            }
        },
        .unary => if (std.mem.eql(u8, ctx.token(node).text, "&")) {
            return pointerTo(ctx, try lvalueAddress(ctx, (try ctx.children(node))[0]));
        },
        .cast => {
            const parts = try ctx.children(node);
            var result = try evaluate(ctx, parts[1]);
            result.type = try declaration.typeName(ctx, parts[0]);
            if (result.symbol == null and ctx.types.isInteger(result.type)) {
                result.addend = constant.fit(ctx, result.type, result.addend);
            }
            return result;
        },
        .conditional => {
            const parts = try ctx.children(node);
            if (parts.len != 3) return ctx.fail(node, "not a constant expression");
            const chosen: usize = if ((try constant.evaluate(ctx, parts[0])).value != 0) 1 else 2;
            var result = try evaluate(ctx, parts[chosen]);
            if (result.symbol == null and ctx.types.isInteger(result.type)) {
                result.type = try constant.conditionalType(ctx, result.type, parts[3 - chosen]);
                result.addend = constant.fit(ctx, result.type, result.addend);
            }
            return result;
        },
        .binary => {
            const parts = try ctx.children(node);
            const text = ctx.token(node).text;
            if (std.mem.eql(u8, text, "+") or std.mem.eql(u8, text, "-")) {
                var left = try evaluate(ctx, parts[0]);
                var right = try evaluate(ctx, parts[1]);
                const both = ctx.types.get(left.type).kind == .pointer and ctx.types.get(right.type).kind == .pointer;
                // NOTE: the difference of two label addresses.
                if (both and text[0] == '-' and left.symbol == null and right.symbol == null) {
                    const stride = ctx.types.size(ctx.types.get(left.type).child) orelse return ctx.fail(node, "incomplete type");
                    const difference = @divTrunc(left.addend -% right.addend, @as(i128, @max(stride, 1)));
                    return .{ .addend = difference, .type = types.long_type };
                }
                if (ctx.types.get(right.type).kind == .pointer) std.mem.swap(Address, &left, &right);
                if (ctx.types.get(left.type).kind == .pointer and right.symbol == null) {
                    const stride = ctx.types.size(ctx.types.get(left.type).child) orelse return ctx.fail(node, "incomplete type");
                    const amount = right.addend *% stride;
                    left.addend +%= if (text[0] == '-') 0 -% amount else amount;
                    return left;
                }
            }
        },
        .label_address => {
            const id = ctx.token((try ctx.children(node))[0]).id;
            const labels = if (ctx.function) |function| function.addressed_labels.items else &.{};
            const position = std.mem.findScalar(@TypeOf(id), labels, id) orelse return ctx.fail(node, "no such label");
            const kind = try ctx.types.pointer(ctx.arena, types.void_type);
            return .{ .addend = @intCast(position + 1), .type = kind };
        },
        else => {},
    }
    const found = try constant.evaluate(ctx, node);
    return .{ .addend = found.value, .type = found.type };
}

fn lvalueAddress(ctx: *Context, node: u32) Error!Address {
    switch (ctx.tag(node)) {
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse return ctx.undeclared(node);
            switch (symbol.storage) {
                .global => |found| return .{ .symbol = found.name, .type = symbol.type },
                .function => |name| {
                    try ctx.referenced.put(ctx.arena, ctx.token(node).id, {});
                    return .{ .symbol = name, .type = symbol.type };
                },
                else => return ctx.fail(node, "not a constant expression"),
            }
        },
        .string => {
            const text = try literal.string(ctx, node);
            const made = try expression.stringGlobal(ctx, node, text.bytes, text.width);
            const kind = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = text.element, .count = text.count() });
            return .{ .symbol = made.name, .type = kind };
        },
        .compound_literal => {
            const parts = try ctx.children(node);
            var kind = try declaration.typeName(ctx, parts[0]);
            kind = try global.completeArray(ctx, parts[1], kind);
            const name = try std.fmt.allocPrintSentinel(ctx.arena, ".Lliteral{d}", .{ctx.strings}, 0);
            ctx.strings += 1;
            _ = try global.define(ctx, node, name, kind, .{ .local = true }, parts[1]);
            return .{ .symbol = name, .type = kind };
        },
        .index => {
            const parts = try ctx.children(node);
            var base = try evaluate(ctx, parts[0]);
            var index = try evaluate(ctx, parts[1]);
            if (ctx.types.get(index.type).kind == .pointer) std.mem.swap(Address, &base, &index);
            if (ctx.types.get(base.type).kind != .pointer) return ctx.fail(node, "not a pointer or array");
            base.type = ctx.types.get(base.type).child;
            const stride = ctx.types.size(base.type) orelse return ctx.fail(node, "incomplete type");
            base.addend +%= index.addend *% stride;
            return base;
        },
        .member_access => {
            const parts = try ctx.children(node);
            var base: Address = undefined;
            if (std.mem.eql(u8, ctx.token(node).text, "->")) {
                base = try evaluate(ctx, parts[0]);
                base.type = ctx.types.get(base.type).child;
            } else {
                base = try lvalueAddress(ctx, parts[0]);
            }
            const holder = ctx.types.get(base.type).record orelse return ctx.fail(node, "only a struct or union has members");
            const member = record.find(ctx, holder, ctx.token(parts[1]).id) orelse return ctx.fail(node, "no such member");
            base.addend +%= member.offset;
            base.type = member.type;
            return base;
        },
        .unary => if (std.mem.eql(u8, ctx.token(node).text, "*")) {
            var found = try evaluate(ctx, (try ctx.children(node))[0]);
            found.type = ctx.types.get(found.type).child;
            return found;
        },
        else => {},
    }
    return ctx.fail(node, "not a constant expression");
}
