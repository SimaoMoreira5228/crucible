const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declarations = @import("declaration.zig");
const expression = @import("expression.zig");
const global = @import("global.zig");

const Context = context.Context;
const Error = context.Error;

pub fn declaration(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const specified = try declarations.specifiers(ctx, parts);
    for (parts[specified.count..]) |item| {
        if (ctx.tag(item) != .init_declarator) return ctx.fail(item, "unsupported declaration");
        const inner = try ctx.children(item);
        const declared = try declarations.declarator(ctx, inner[0], specified.type);
        const id = declared.name orelse return ctx.fail(item, "a declaration without a name");
        const initial: ?u32 = if (inner.len > 1) inner[1] else null;

        if (specified.typedef) {
            try ctx.declare(id, .{ .type = declared.type, .storage = .type_name });
        } else if (ctx.types.get(declared.type).kind == .function) {
            try ctx.declare(id, .{ .type = declared.type, .storage = .function });
        } else if (specified.static or specified.external) {
            try global.declare(ctx, item, id, declared.type, specified, initial);
        } else {
            try variable(ctx, item, id, declared.type, initial);
        }
    }
}

fn variable(ctx: *Context, node: u32, id: @import("../lex/identifiers.zig").Id, declared: types.Id, initial: ?u32) Error!void {
    const function = ctx.function.?;
    var kind = declared;
    if (initial) |found| kind = try global.completeArray(ctx, found, kind);
    const size = ctx.types.size(kind) orelse return ctx.fail(node, "a variable of incomplete type");

    if (ctx.types.get(kind).kind != .array and !function.addressed.contains(id)) {
        const handle = try ctx.check(node, c.ig_builder_var(function.builder, try ctx.irType(node, kind)));
        try ctx.declare(id, .{ .type = kind, .storage = .{ .variable = handle } });
        if (initial) |found| {
            const value = try expression.rvalue(ctx, found);
            _ = try expression.write(ctx, node, .{ .type = kind, .target = .{ .variable = handle } }, value);
        }
        return;
    }

    const byte = try ctx.irType(node, types.char_type);
    const length = try expression.integer(ctx, node, types.long_type, @intCast(@max(size, 1)));
    const address = try ctx.check(node, c.ig_alloca(function.builder, byte, length.value, ctx.types.alignment(kind)));
    try ctx.declare(id, .{ .type = kind, .storage = .{ .local = address } });
    if (initial) |found| try initialize(ctx, found, kind, address);
}

fn initialize(ctx: *Context, node: u32, kind: types.Id, address: *c.ig_value) Error!void {
    const found = ctx.types.get(kind);
    if (found.kind != .array) {
        var value = node;
        if (ctx.tag(node) == .initializer_list) value = (try ctx.children(node))[0];
        const result = try expression.rvalue(ctx, value);
        _ = try expression.write(ctx, node, .{ .type = kind, .target = .{ .address = address } }, result);
        return;
    }

    const element = found.child;
    const stride = ctx.types.size(element).?;
    const count = found.count.?;
    var filled: u64 = 0;
    if (ctx.tag(node) == .string and ctx.types.get(element).bits == 8) {
        const bytes = try @import("literal.zig").string(ctx, node);
        for (bytes[0..@min(bytes.len, count)], 0..) |byte, index| {
            const value = try expression.integer(ctx, node, types.char_type, @as(i8, @bitCast(byte)));
            const target = try expression.offset(ctx, node, address, index);
            _ = try expression.write(ctx, node, .{ .type = element, .target = .{ .address = target } }, value);
        }
        filled = @min(bytes.len, count);
    } else {
        if (ctx.tag(node) != .initializer_list) return ctx.fail(node, "unsupported array initializer");
        for (try ctx.children(node)) |item| {
            if (ctx.tag(item) == .designation) return ctx.fail(item, "designated initializers are not supported yet");
            if (filled >= count) return ctx.fail(item, "too many initializers");
            try initialize(ctx, item, element, try expression.offset(ctx, item, address, filled * stride));
            filled += 1;
        }
    }
    // NOTE: the elements left out are zero.
    while (filled < count) : (filled += 1) {
        const target = try expression.offset(ctx, node, address, filled * stride);
        try zero(ctx, node, element, target);
    }
}

fn zero(ctx: *Context, node: u32, kind: types.Id, address: *c.ig_value) Error!void {
    const found = ctx.types.get(kind);
    if (found.kind != .array) {
        const value = try expression.integer(ctx, node, types.int_type, 0);
        _ = try expression.write(ctx, node, .{ .type = kind, .target = .{ .address = address } }, value);
        return;
    }
    const stride = ctx.types.size(found.child).?;
    for (0..found.count.?) |index| {
        try zero(ctx, node, found.child, try expression.offset(ctx, node, address, index * stride));
    }
}
