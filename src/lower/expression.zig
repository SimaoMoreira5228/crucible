const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");
const literal = @import("literal.zig");
const declaration = @import("declaration.zig");
const call = @import("call.zig");
const operator = @import("operator.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

fn builder(ctx: *Context) *c.ig_builder {
    return ctx.function.?.builder;
}

pub fn integer(ctx: *Context, node: u32, kind: types.Id, value: i64) Error!Value {
    const ty = try ctx.irType(node, kind);
    return .{ .type = kind, .value = try ctx.check(node, c.ig_const_int(builder(ctx), ty, constant.fit(ctx, kind, value))) };
}

pub fn convert(ctx: *Context, node: u32, from: Value, to: types.Id) Error!Value {
    const target = ctx.types.get(to);
    if (target.kind == .void) return .{ .type = to };
    const value = from.value orelse return ctx.fail(node, "a void value is used");
    const source = ctx.types.get(from.type);
    if (!ctx.types.isScalar(to)) return ctx.fail(node, "unsupported conversion");

    const b = builder(ctx);
    if (target.kind == .boolean) {
        if (source.kind == .boolean) return .{ .type = to, .value = value };
        const set = try truth(ctx, node, from);
        return .{ .type = to, .value = try ctx.check(node, c.ig_zext(b, set, try ctx.irType(node, to))) };
    }
    const ty = try ctx.irType(node, to);
    if (source.kind == .pointer or target.kind == .pointer) {
        if (source.kind == .pointer and target.kind == .pointer) return .{ .type = to, .value = value };
        // NOTE: pointers and integers meet at 64 bits.
        var wide = value;
        if (source.kind != .pointer and source.bits < 64) {
            const long = try ctx.irType(node, types.long_type);
            wide = try ctx.check(node, if (source.signed) c.ig_sext(b, value, long) else c.ig_zext(b, value, long));
        }
        if (target.kind == .pointer) return .{ .type = to, .value = try ctx.check(node, c.ig_bitcast(b, wide, ty)) };
        const long = try ctx.irType(node, types.long_type);
        const bits = try ctx.check(node, c.ig_bitcast(b, wide, long));
        if (target.bits == 64) return .{ .type = to, .value = bits };
        return .{ .type = to, .value = try ctx.check(node, c.ig_trunc(b, bits, ty)) };
    }
    if (source.bits == target.bits) return .{ .type = to, .value = value };
    const result = if (source.bits > target.bits)
        c.ig_trunc(b, value, ty)
    else if (source.signed)
        c.ig_sext(b, value, ty)
    else
        c.ig_zext(b, value, ty);
    return .{ .type = to, .value = try ctx.check(node, result) };
}

pub fn truth(ctx: *Context, node: u32, from: Value) Error!*c.ig_value {
    const value = from.value orelse return ctx.fail(node, "a void value is used as a condition");
    const b = builder(ctx);
    const ty = try ctx.irType(node, from.type);
    const zero = try ctx.check(node, if (ctx.types.get(from.type).kind == .pointer)
        c.ig_const_null(b, ty)
    else
        c.ig_const_int(b, ty, 0));
    return ctx.check(node, c.ig_icmp(b, c.IG_CMP_NE, value, zero));
}

pub fn condition(ctx: *Context, node: u32) Error!*c.ig_value {
    return truth(ctx, node, try rvalue(ctx, node));
}

pub fn read(ctx: *Context, node: u32, place: Place) Error!Value {
    const b = builder(ctx);
    const found = ctx.types.get(place.type);
    switch (place.target) {
        .variable => |variable| return .{ .type = place.type, .value = try ctx.check(node, c.ig_builder_use(b, variable)) },
        .address => |address| {
            // NOTE: arrays and functions turn into pointers where a value is wanted.
            if (found.kind == .array) return .{ .type = try ctx.types.pointer(ctx.arena, found.child), .value = address };
            if (found.kind == .function) return .{ .type = try ctx.types.pointer(ctx.arena, place.type), .value = address };
            const ty = try ctx.irType(node, place.type);
            return .{ .type = place.type, .value = try ctx.check(node, c.ig_load(b, ty, address, 0, 0)) };
        },
    }
}

pub fn write(ctx: *Context, node: u32, place: Place, value: Value) Error!Value {
    const converted = try convert(ctx, node, value, place.type);
    const b = builder(ctx);
    switch (place.target) {
        .variable => |variable| try ctx.succeed(node, c.ig_builder_def(b, variable, converted.value)),
        .address => |address| _ = try ctx.check(node, c.ig_store(b, address, converted.value, 0, 0)),
    }
    return converted;
}

pub fn offset(ctx: *Context, node: u32, base: *c.ig_value, bytes: u64) Error!*c.ig_value {
    if (bytes == 0) return base;
    const amount = try integer(ctx, node, types.long_type, @intCast(bytes));
    return ctx.check(node, c.ig_ptradd(builder(ctx), base, amount.value, 0));
}

fn globalPlace(ctx: *Context, node: u32, kind: types.Id, global: *c.ig_global) Error!Place {
    const address = try ctx.check(node, c.ig_global_addr(builder(ctx), global));
    return .{ .type = kind, .target = .{ .address = address } };
}

pub fn stringLiteral(ctx: *Context, node: u32) Error!struct { global: *c.ig_global, length: u64 } {
    const bytes = try literal.string(ctx, node);
    var name: [32]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&name, ".Lstr{d}", .{ctx.strings}, 0) catch unreachable;
    ctx.strings += 1;

    const byte = try ctx.irType(node, types.char_type);
    const ty = try ctx.check(node, c.ig_type_vector(ctx.context, @intCast(bytes.len), byte, 0));
    const global = try ctx.check(node, c.ig_global_new(ctx.module, text.ptr, ty, 0));
    try ctx.succeed(node, c.ig_global_set_initializer(global, bytes.ptr, bytes.len));
    try ctx.succeed(node, c.ig_global_set_const(global, 1));
    try ctx.succeed(node, c.ig_global_set_linkage(global, c.IG_LINKAGE_LOCAL));
    return .{ .global = global, .length = bytes.len };
}

pub fn lvalue(ctx: *Context, node: u32) Error!Place {
    switch (ctx.tag(node)) {
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse return ctx.fail(node, "undeclared name");
            switch (symbol.storage) {
                .variable => |variable| return .{ .type = symbol.type, .target = .{ .variable = variable } },
                .local => |address| return .{ .type = symbol.type, .target = .{ .address = address } },
                .global => |global| return globalPlace(ctx, node, symbol.type, global),
                .function, .type_name, .constant => return ctx.fail(node, "not something that can be assigned to"),
            }
        },
        .unary => {
            if (!std.mem.eql(u8, ctx.token(node).text, "*")) return ctx.fail(node, "not something that can be assigned to");
            const pointer = try rvalue(ctx, (try ctx.children(node))[0]);
            return dereference(ctx, node, pointer);
        },
        .index => {
            const parts = try ctx.children(node);
            const base = try rvalue(ctx, parts[0]);
            const index = try rvalue(ctx, parts[1]);
            return dereference(ctx, node, try operator.apply(ctx, node, "+", base, index));
        },
        .string => {
            const found = try stringLiteral(ctx, node);
            const kind = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = types.char_type, .count = found.length });
            return globalPlace(ctx, node, kind, found.global);
        },
        .member_access => return ctx.fail(node, "structures and unions are not supported yet"),
        else => return ctx.fail(node, "not something that can be assigned to"),
    }
}

fn dereference(ctx: *Context, node: u32, pointer: Value) Error!Place {
    const found = ctx.types.get(pointer.type);
    if (found.kind != .pointer) return ctx.fail(node, "only a pointer can be dereferenced");
    return .{ .type = found.child, .target = .{ .address = pointer.value.? } };
}

pub fn rvalue(ctx: *Context, node: u32) Error!Value {
    switch (ctx.tag(node)) {
        .number, .character => {
            const found = try literal.integer(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse return ctx.fail(node, "undeclared name");
            if (symbol.storage == .constant) return integer(ctx, node, symbol.type, symbol.storage.constant);
            if (symbol.storage == .function) return call.address(ctx, node, symbol.type);
            return read(ctx, node, try lvalue(ctx, node));
        },
        .string, .index => return read(ctx, node, try lvalue(ctx, node)),
        .unary => return operator.unary(ctx, node),
        .postfix => return operator.step(ctx, node, (try ctx.children(node))[0], true),
        .binary => return operator.binary(ctx, node),
        .assign => return operator.assignment(ctx, node),
        .comma => {
            const parts = try ctx.children(node);
            _ = try rvalue(ctx, parts[0]);
            return rvalue(ctx, parts[1]);
        },
        .cast => {
            const parts = try ctx.children(node);
            const kind = try declaration.typeName(ctx, parts[0]);
            return convert(ctx, node, try rvalue(ctx, parts[1]), kind);
        },
        .conditional => return operator.conditional(ctx, node),
        .call => return call.lower(ctx, node),
        .size_of => {
            const operand = (try ctx.children(node))[0];
            if (ctx.tag(operand) == .type_name) {
                const found = try constant.evaluate(ctx, node);
                return integer(ctx, node, found.type, found.value);
            }
            const size = ctx.types.size(try typeOf(ctx, operand)) orelse return ctx.fail(node, "incomplete type");
            return integer(ctx, node, types.unsigned_long, @intCast(size));
        },
        .align_of => {
            const found = try constant.evaluate(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        else => return ctx.fail(node, "this expression is not supported yet"),
    }
}

// TODO: `sizeof` types only the operand forms it is usually given.
fn typeOf(ctx: *Context, node: u32) Error!types.Id {
    switch (ctx.tag(node)) {
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse return ctx.fail(node, "undeclared name");
            return symbol.type;
        },
        .number, .character => return (try literal.integer(ctx, node)).type,
        .string => return ctx.types.add(ctx.arena, .{
            .kind = .array,
            .child = types.char_type,
            .count = (try literal.string(ctx, node)).len,
        }),
        .cast => return declaration.typeName(ctx, (try ctx.children(node))[0]),
        .index, .unary => {
            if (ctx.tag(node) == .unary and !std.mem.eql(u8, ctx.token(node).text, "*")) {
                return ctx.fail(node, "sizeof this expression is not supported yet");
            }
            const base = ctx.types.get(try typeOf(ctx, (try ctx.children(node))[0]));
            if (base.kind != .pointer and base.kind != .array) return ctx.fail(node, "not a pointer or array");
            return base.child;
        },
        else => return ctx.fail(node, "sizeof this expression is not supported yet"),
    }
}
