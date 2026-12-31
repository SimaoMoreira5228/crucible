const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declarations = @import("declaration.zig");
const expression = @import("expression.zig");
const global = @import("global.zig");
const vector = @import("vector.zig");
const control = @import("control.zig");
const variable_array = @import("variable_array.zig");
const scope_exit = @import("scope_exit.zig");
const literal = @import("literal.zig");
const debug = @import("debug.zig");
const module = @import("module.zig");

const Context = context.Context;
const Error = context.Error;

pub fn declaration(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const scope = if (ctx.function) |function| function.scope else 0;
    const alone = parts.len > 0 and ctx.tag(parts[parts.len - 1]) != .init_declarator;
    const specified = try declarations.scopedSpecifiers(ctx, parts, scope, alone);
    for (parts[specified.count..]) |item| {
        if (ctx.tag(item) != .init_declarator) return ctx.fail(item, "unsupported declaration");
        const note = try ctx.note(item);
        const inner = try ctx.children(item);
        var declared = try declarations.declarator(ctx, inner[0], specified.type, specified.written);
        if (specified.deduced) {
            if (inner.len < 2 or specified.static or specified.external) {
                return ctx.fail(item, "a type cannot be deduced here");
            }
            var found = try expression.typeOf(ctx, inner[1]);
            const kind = ctx.types.get(found);
            if (kind.kind == .array) found = try ctx.types.pointer(ctx.arena, kind.child);
            if (kind.kind == .function) found = try ctx.types.pointer(ctx.arena, found);
            declared.type = ctx.types.plain(found);
            declared.written = 0;
        }
        const spelled = declared.type;
        declared.type = try declarations.attributed(ctx, item, declared.type);
        if (declared.type != spelled) declared.written = 0;
        const id = declared.name orelse return ctx.fail(item, "a declaration without a name");
        if (specified.typedef) {
            declared.type = try declarations.aliasAligned(ctx, declared.type, note.alignment);
        } else if (ctx.types.get(declared.type).kind != .function) {
            const wanted = @max(note.alignment, specified.alignment);
            declared.type = try declarations.overaligned(ctx, declared.type, wanted);
        }
        const initial: ?u32 = if (inner.len > 1) inner[1] else null;
        if (note.cleanup != null) {
            const function_type = ctx.types.get(declared.type).kind == .function;
            if (specified.typedef or specified.static or specified.external or function_type) {
                return ctx.fail(item, "cleanup applies only to automatic variables");
            }
        }

        if (note.alias != null) return ctx.fail(item, "an alias can only be declared at file scope");
        const automatic = !specified.static and !specified.external and !specified.typedef and
            ctx.types.get(declared.type).kind != .function;
        if (note.section != null and automatic) {
            return ctx.fail(item, "section applies only to variables with static storage");
        }
        if (specified.thread_local and !specified.static and !specified.external) {
            return ctx.fail(item, "a thread local variable must be static or extern");
        }
        if (specified.typedef) {
            var written: debug.Ref = 0;
            if (ctx.debug != null) {
                written = try debug.typedef(ctx, item, id, try debug.resolve(ctx, item, declared.written, declared.type));
            }
            try ctx.declare(id, .{ .type = declared.type, .storage = .type_name, .written = written });
        } else if (ctx.types.get(declared.type).kind == .function) {
            try declarations.declareFunction(ctx, item, id, declared.type, note);
        } else if (specified.constant and ctx.types.isInteger(declared.type) and initial != null and
            note.cleanup == null and note.section == null)
        {
            try global.constantObject(ctx, id, declared.type, initial.?);
        } else if (specified.static or specified.external) {
            try global.declare(ctx, item, id, declared.type, specified, initial, declared.written);
        } else {
            try variable(ctx, item, id, declared.type, declared.written, initial);
        }
    }
}

fn variable(
    ctx: *Context,
    node: u32,
    id: @import("../lex/identifiers.zig").Id,
    declared: types.Id,
    written: debug.Ref,
    initial: ?u32,
) Error!void {
    const function = ctx.function.?;
    var kind = declared;
    const note = try ctx.note(node);
    if (variable_array.isVariable(ctx, kind)) {
        if (initial != null) return ctx.fail(node, "a variable length array cannot be initialized");
        const alignment = @max(ctx.types.alignment(kind), note.alignment);
        const address = try variable_array.allocate(ctx, node, kind, alignment);
        if (note.cleanup) |token| try scope_exit.declareCleanup(ctx, node, token, address);
        return ctx.declare(id, .{ .type = kind, .storage = .{ .local = address } });
    }
    if (initial) |found| kind = try global.completeArray(ctx, found, kind);
    var described = debug.Variable{ .name = id, .type = kind, .written = if (kind == declared) written else 0 };
    const size = ctx.types.size(kind) orelse return ctx.fail(node, "a variable of incomplete type");

    const kind_type = ctx.types.get(kind);
    const needs_memory = kind_type.kind == .array or ctx.isRecord(kind) or kind_type.kind == .vector or
        ctx.types.isVolatile(kind) or ctx.types.isAtomic(kind) or function.addressed.contains(id) or
        note.cleanup != null or (ctx.memory_locals and module.keptInMemory(ctx, kind));
    if (!needs_memory) {
        const handle = try ctx.check(node, c.ig_builder_var(function.builder, try ctx.irType(node, kind)));
        try ctx.declare(id, .{ .type = kind, .storage = .{ .variable = handle } });
        try debug.variable(ctx, node, described);
        if (initial) |item| {
            const value = try expression.rvalue(ctx, item);
            _ = try expression.initializeWrite(ctx, node, .{ .type = kind, .target = .{ .variable = handle } }, value);
        } else if (note.symbol == null) {
            // NOTE: C leaves it indeterminate each time this is reached, so the last value need not be kept.
            const zero = try expression.integer(ctx, node, types.int_type, 0);
            _ = try expression.initializeWrite(ctx, node, .{ .type = kind, .target = .{ .variable = handle } }, zero);
        }
        return;
    }

    const alignment = @max(ctx.types.alignment(kind), note.alignment);
    const address = try control.allocate(ctx, node, size, alignment);
    try ctx.declare(id, .{ .type = kind, .storage = .{ .local = address } });
    described.address = address;
    try debug.variable(ctx, node, described);
    if (initial) |found| try initialize(ctx, found, kind, address);
    if (note.cleanup) |token| try scope_exit.declareCleanup(ctx, node, token, address);
}

pub fn compoundLiteral(ctx: *Context, node: u32) Error!context.Place {
    const parts = try ctx.children(node);
    var kind = try declarations.typeName(ctx, parts[0]);
    kind = try global.completeArray(ctx, parts[1], kind);
    if (ctx.function == null) return ctx.fail(node, "this compound literal is not supported yet");
    const size = ctx.types.size(kind) orelse return ctx.fail(node, "an object of incomplete type");

    const address = try control.allocate(ctx, node, size, ctx.types.alignment(kind));
    try initialize(ctx, parts[1], kind, address);
    return .{ .type = kind, .target = .{ .address = address } };
}

fn initializeVector(ctx: *Context, node: u32, kind: types.Id, address: *c.ig_value) Error!void {
    const lane = ctx.types.get(kind).child;
    const stride = ctx.types.size(lane).?;
    var value = try vector.zero(ctx, node, kind);
    for (try global.elements(ctx, node, kind)) |element| {
        var written = element.node;
        if (ctx.tag(written) == .initializer_list) written = (try ctx.children(written))[0];
        const given = try expression.convert(ctx, written, try expression.rvalue(ctx, written), lane);
        const index: u32 = @intCast(element.offset / stride);
        value = try ctx.check(written, c.ig_insert(ctx.function.?.builder, value, given.value.?, index));
    }
    const place = context.Place{ .type = kind, .target = .{ .address = address } };
    _ = try expression.initializeWrite(ctx, node, place, .{ .type = kind, .value = value });
}

fn coversAll(ctx: *Context, elements: []const global.Element, size: u64) bool {
    var end: u64 = 0;
    for (elements) |element| {
        if (element.bits != null or element.offset != end) return false;
        end += ctx.types.size(element.type) orelse return false;
    }
    return end == size;
}

fn initialize(ctx: *Context, initial: u32, kind: types.Id, address: *c.ig_value) Error!void {
    const node = try global.unbraced(ctx, initial, kind);
    const found = ctx.types.get(kind);
    const listed = ctx.tag(node) == .initializer_list;
    const text = try global.holds(ctx, kind, node);
    if (!listed and !text) {
        if (found.kind == .array) return ctx.fail(node, "braces around this initializer are needed");
        const value = try expression.rvalue(ctx, node);
        _ = try expression.initializeWrite(ctx, node, .{ .type = kind, .target = .{ .address = address } }, value);
        return;
    }
    if (found.kind != .array and found.kind != .record and found.kind != .vector) {
        return initialize(ctx, (try ctx.children(node))[0], kind, address);
    }

    // NOTE: a vector stored whole can stay in a register, and one stored a lane at a time cannot.
    if (found.kind == .vector and listed) return initializeVector(ctx, node, kind, address);

    const size = ctx.types.size(kind).?;
    const listed_elements: []const global.Element = if (text) &.{} else try global.elements(ctx, node, kind);
    // NOTE: what the initializer leaves out is zero.
    if (text or !coversAll(ctx, listed_elements, size)) {
        const zero = try expression.integer(ctx, node, types.int_type, 0);
        try expression.memory(ctx, node, "memset", address, zero.value.?, size);
    }
    if (text) {
        const string = try literal.string(ctx, node);
        for (0..@min(string.count(), found.count.?)) |index| {
            const value = try expression.integer(ctx, node, found.child, string.at(index));
            const target = try expression.offset(ctx, node, address, index * string.width);
            _ = try expression.initializeWrite(ctx, node, .{ .type = found.child, .target = .{ .address = target } }, value);
        }
        return;
    }
    for (listed_elements) |element| {
        const target = try expression.offset(ctx, element.node, address, element.offset);
        if (element.bits) |bits| {
            var value = element.node;
            if (ctx.tag(value) == .initializer_list) value = (try ctx.children(value))[0];
            const place = context.Place{ .type = element.type, .bits = bits, .target = .{ .address = target } };
            _ = try expression.initializeWrite(ctx, value, place, try expression.rvalue(ctx, value));
            continue;
        }
        try initialize(ctx, element.node, element.type, target);
    }
}
