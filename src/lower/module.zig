const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declarations = @import("declaration.zig");
const statement = @import("statement.zig");
const control = @import("control.zig");
const global = @import("global.zig");
const call = @import("call.zig");
const record = @import("record.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;

pub fn translationUnit(ctx: *Context) Error!void {
    for (try ctx.children(ctx.tree.root())) |node| {
        switch (ctx.tag(node)) {
            .function_definition => try definition(ctx, node),
            .declaration => try fileDeclaration(ctx, node),
            .static_assert => {},
            else => return ctx.fail(node, "unsupported declaration"),
        }
    }
}

fn fileDeclaration(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const alone = parts.len > 0 and ctx.tag(parts[parts.len - 1]) != .init_declarator;
    const specified = try declarations.scopedSpecifiers(ctx, parts, 0, alone);
    for (parts[specified.count..]) |item| {
        if (ctx.tag(item) != .init_declarator) return ctx.fail(item, "unsupported declaration");
        try ctx.rejectLayoutAttributes(item);
        const inner = try ctx.children(item);
        const declared = try declarations.declarator(ctx, inner[0], specified.type);
        const id = declared.name orelse return ctx.fail(item, "a declaration without a name");
        if (specified.typedef) {
            try ctx.declare(id, .{ .type = declared.type, .storage = .type_name });
        } else if (ctx.types.get(declared.type).kind == .function) {
            try ctx.declare(id, .{ .type = declared.type, .storage = .function });
        } else {
            try global.declare(ctx, item, id, declared.type, specified, if (inner.len > 1) inner[1] else null);
        }
    }
}

// NOTE: names whose address is taken anywhere in the function, which must live in memory.
fn findAddressed(ctx: *Context, node: u32, function: *context.Function) Error!void {
    const size = ctx.tree.nodes.items(.size)[node];
    var index = node + 1 - size;
    while (index <= node) : (index += 1) {
        if (ctx.tag(index) != .unary or !std.mem.eql(u8, ctx.token(index).text, "&")) continue;
        const operand = index - 1;
        if (ctx.tag(operand) == .identifier) try function.addressed.put(ctx.arena, ctx.token(operand).id, {});
    }
}

fn definition(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const specified = try declarations.specifiers(ctx, parts);
    const declared = try declarations.declarator(ctx, parts[specified.count], specified.type);
    const id = declared.name orelse return ctx.fail(node, "a function without a name");
    const signature = ctx.types.get(declared.type);
    if (signature.kind != .function) return ctx.fail(node, "not a function");
    if (signature.variadic) return ctx.fail(node, "variadic definitions are not supported yet");
    if (parts.len != specified.count + 2) return ctx.fail(node, "old style definitions are not supported yet");
    try ctx.declare(id, .{ .type = declared.type, .storage = .function });

    const parameters = try ctx.arena.alloc(?*c.ig_type, signature.parameters.len);
    for (signature.parameters, parameters) |kind, *parameter| {
        parameter.* = try ctx.irType(node, kind);
    }
    const name = try call.symbolName(ctx, id);
    const result = try ctx.irType(node, signature.child);
    const emitted = try ctx.check(node, c.ig_func_new(
        ctx.module,
        name.ptr,
        c.IG_CC_C,
        parameters.ptr,
        parameters.len,
        result,
    ));
    if (specified.static) try ctx.succeed(node, c.ig_func_set_linkage(emitted, c.IG_LINKAGE_LOCAL));
    for (signature.parameters, 0..) |kind, index| {
        if (!ctx.isRecord(kind)) continue;
        const layout = try record.layout(ctx, node, kind);
        try ctx.succeed(node, c.ig_func_set_param_struct(emitted, @intCast(index), layout));
    }
    if (ctx.isRecord(signature.child)) {
        try ctx.succeed(node, c.ig_func_set_result_struct(emitted, try record.layout(ctx, node, signature.child)));
    }

    var function = context.Function{
        .builder = try ctx.check(node, c.ig_builder_new(emitted)),
        .result = signature.child,
    };
    ctx.function = &function;
    defer ctx.function = null;
    const body = parts[parts.len - 1];
    try findAddressed(ctx, body, &function);

    const scope = ctx.enterScope();
    function.scope = scope;
    for (signature.parameters, declared.parameters, 0..) |kind, parameter, index| {
        const parameter_id = parameter orelse return ctx.fail(node, "a parameter without a name");
        var handle = try ctx.check(node, c.ig_builder_param_var(function.builder, @intCast(index)));
        // NOTE: a struct arrives as the address of the callee's own copy.
        if (ctx.isRecord(kind)) {
            const address = try ctx.check(node, c.ig_builder_use(function.builder, handle));
            try ctx.declare(parameter_id, .{ .type = kind, .storage = .{ .local = address } });
            continue;
        }
        if (!function.addressed.contains(parameter_id)) {
            try ctx.declare(parameter_id, .{ .type = kind, .storage = .{ .variable = handle } });
            continue;
        }
        try spill(ctx, node, parameter_id, kind, &handle);
    }
    try statement.statement(ctx, body);
    try finish(ctx, node);
    try ctx.leaveScope(scope);
}

fn spill(ctx: *Context, node: u32, id: Id, kind: types.Id, handle: **c.ig_var) Error!void {
    const builder = ctx.function.?.builder;
    const byte = try ctx.irType(node, types.char_type);
    const long = try ctx.irType(node, types.long_type);
    const length = try ctx.check(node, c.ig_const_int(builder, long, @intCast(ctx.types.size(kind).?)));
    const address = try ctx.check(node, c.ig_alloca(builder, byte, length, ctx.types.alignment(kind)));
    const value = try ctx.check(node, c.ig_builder_use(builder, handle.*));
    _ = try ctx.check(node, c.ig_store(builder, address, value, 0, 0));
    try ctx.declare(id, .{ .type = kind, .storage = .{ .local = address } });
}

fn finish(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    if (!function.terminated) {
        // NOTE: falling off the end of `main` returns zero, elsewhere the value is left unspecified.
        var value: ?*c.ig_value = null;
        if (function.result != types.void_type) {
            const ty = try ctx.irType(node, function.result);
            const is_pointer = !ctx.types.isInteger(function.result);
            value = try ctx.check(node, if (is_pointer)
                c.ig_const_null(function.builder, ty)
            else
                c.ig_const_int(function.builder, ty, 0));
        }
        try ctx.succeed(node, c.ig_builder_ret(function.builder, value));
    }
    var labels = function.labels.keyIterator();
    while (labels.next()) |label| {
        if (!function.defined_labels.contains(label.*)) return ctx.fail(node, "undefined label");
    }
    for (function.blocks.items) |block| {
        try ctx.succeed(node, c.ig_builder_seal(function.builder, block));
    }
}
