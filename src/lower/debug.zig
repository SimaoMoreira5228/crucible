const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;

// NOTE: a type as INGOT numbers it for debuggers, where 0 is also used for "derive it from the C type".
pub const Ref = u32;

pub const State = struct {
    types: std.AutoHashMapUnmanaged(types.Id, Ref) = .empty,
    // NOTE: described as incomplete until the unit ends, so that members may point back.
    records: std.AutoArrayHashMapUnmanaged(*types.Record, Ref) = .empty,
    enums: std.AutoHashMapUnmanaged(types.Id, Ref) = .empty,
};

pub const Position = struct {
    file: u32,
    line: u32,
};

pub fn position(ctx: *const Context, node: u32) ?Position {
    const found = ctx.token(node);
    if (found.file >= ctx.debug_files.len) return null;
    return .{ .file = ctx.debug_files[found.file], .line = found.line };
}

fn valid(ctx: *Context, node: u32, ref: Ref) Error!Ref {
    if (ref == c.IG_DEBUG_TYPE_INVALID) return ctx.fail(node, "internal error: INGOT rejected a debug type");
    return ref;
}

fn name(ctx: *Context, id: ?Id) Error![:0]const u8 {
    return ctx.arena.dupeSentinel(u8, if (id) |found| ctx.names.name(found) else "", 0);
}

pub fn pointer(ctx: *Context, node: u32, pointee: Ref) Error!Ref {
    return valid(ctx, node, c.ig_debug_pointer_type(ctx.module, pointee));
}

pub fn array(ctx: *Context, node: u32, element: Ref, count: ?u64) Error!Ref {
    return valid(ctx, node, c.ig_debug_array_type(ctx.module, element, count orelse c.IG_DEBUG_UNKNOWN_COUNT, 0));
}

pub fn function(ctx: *Context, node: u32, result: Ref, signature: types.Type, written: []const Ref) Error!Ref {
    const params = try ctx.arena.alloc(Ref, signature.parameters.len);
    for (params, signature.parameters, 0..) |*param, kind, index| {
        param.* = try resolve(ctx, node, if (index < written.len) written[index] else 0, kind);
    }
    return valid(ctx, node, c.ig_debug_function_type(
        ctx.module,
        result,
        params.ptr,
        params.len,
        @intFromBool(signature.variadic),
        @intFromBool(!signature.unprototyped),
    ));
}

pub fn qualified(ctx: *Context, node: u32, ref: Ref, qualifiers: u8) Error!Ref {
    var result = ref;
    if (qualifiers & types.const_qualifier != 0) {
        result = try valid(ctx, node, c.ig_debug_qualified_type(ctx.module, c.IG_DEBUG_CONST, result));
    }
    if (qualifiers & types.volatile_qualifier != 0) {
        result = try valid(ctx, node, c.ig_debug_qualified_type(ctx.module, c.IG_DEBUG_VOLATILE, result));
    }
    if (qualifiers & types.restrict_qualifier != 0) {
        result = try valid(ctx, node, c.ig_debug_qualified_type(ctx.module, c.IG_DEBUG_RESTRICT, result));
    }
    return result;
}

pub fn atomic(ctx: *Context, node: u32, ref: Ref) Error!Ref {
    return valid(ctx, node, c.ig_debug_qualified_type(ctx.module, c.IG_DEBUG_ATOMIC, ref));
}

pub fn typedef(ctx: *Context, node: u32, id: Id, ref: Ref) Error!Ref {
    return valid(ctx, node, c.ig_debug_typedef(ctx.module, (try name(ctx, id)).ptr, ref));
}

// NOTE: `written` keeps the typedef names that the C type has lost.
pub fn resolve(ctx: *Context, node: u32, written: Ref, id: types.Id) Error!Ref {
    return if (written != 0) written else typeOf(ctx, node, id);
}

pub fn typeOf(ctx: *Context, node: u32, id: types.Id) Error!Ref {
    const state = ctx.debug.?;
    if (state.types.get(id)) |known| return known;
    const found = try describe(ctx, node, id);
    try state.types.put(ctx.arena, id, found);
    return found;
}

fn describe(ctx: *Context, node: u32, id: types.Id) Error!Ref {
    const value = ctx.types.get(id);
    if (value.atomic) |plain| return atomic(ctx, node, try typeOf(ctx, node, plain));
    if (value.qualifiers != 0) {
        if (value.unqualified) |plain| {
            return qualified(ctx, node, try typeOf(ctx, node, plain), value.qualifiers);
        }
    }
    switch (value.kind) {
        .void => return 0,
        .boolean => return base(ctx, node, "_Bool", 1, c.IG_DEBUG_BOOLEAN),
        .integer => {
            if (value.enum_identity) |identity| {
                if (ctx.debug.?.enums.get(identity)) |known| return known;
            }
            return integer(ctx, node, id, value);
        },
        .floating => {
            const text: [:0]const u8 = if (value.quad) "__float128" else switch (value.bits) {
                32 => "float",
                64 => "double",
                else => "long double",
            };
            return base(ctx, node, text, value.bits / 8, c.IG_DEBUG_FLOAT);
        },
        .pointer => return pointer(ctx, node, try typeOf(ctx, node, value.child)),
        .array => return array(
            ctx,
            node,
            try typeOf(ctx, node, value.child),
            if (value.length == null) value.count else null,
        ),
        .function => return function(ctx, node, try typeOf(ctx, node, value.child), value, &.{}),
        .vector => return valid(ctx, node, c.ig_debug_array_type(
            ctx.module,
            try typeOf(ctx, node, value.child),
            value.count orelse c.IG_DEBUG_UNKNOWN_COUNT,
            1,
        )),
        .record => {
            const record = value.record.?;
            const entry = try ctx.debug.?.records.getOrPut(ctx.arena, record);
            if (!entry.found_existing) {
                entry.value_ptr.* = try valid(ctx, node, c.ig_debug_record_type(
                    ctx.module,
                    (try name(ctx, record.tag)).ptr,
                    @intFromBool(record.is_union),
                ));
            }
            return entry.value_ptr.*;
        },
    }
}

fn base(ctx: *Context, node: u32, text: [:0]const u8, size: u32, encoding: c.ig_debug_encoding) Error!Ref {
    return valid(ctx, node, c.ig_debug_base_type(ctx.module, text.ptr, size, encoding));
}

fn integer(ctx: *Context, node: u32, id: types.Id, value: types.Type) Error!Ref {
    switch (id) {
        types.char_type => return base(ctx, node, "char", 1, c.IG_DEBUG_SIGNED_CHAR),
        types.signed_char => return base(ctx, node, "signed char", 1, c.IG_DEBUG_SIGNED_CHAR),
        types.unsigned_char => return base(ctx, node, "unsigned char", 1, c.IG_DEBUG_UNSIGNED_CHAR),
        types.long_long => return base(ctx, node, "long long", 8, c.IG_DEBUG_SIGNED),
        types.unsigned_long_long => return base(ctx, node, "unsigned long long", 8, c.IG_DEBUG_UNSIGNED),
        else => {},
    }
    const text: [:0]const u8 = switch (value.bits) {
        8 => if (value.signed) "signed char" else "unsigned char",
        16 => if (value.signed) "short" else "unsigned short",
        32 => if (value.signed) "int" else "unsigned int",
        64 => if (value.signed) "long" else "unsigned long",
        else => if (value.signed) "__int128" else "unsigned __int128",
    };
    return base(ctx, node, text, value.bits / 8, if (value.signed) c.IG_DEBUG_SIGNED else c.IG_DEBUG_UNSIGNED);
}

pub fn enumeration(
    ctx: *Context,
    node: u32,
    kind: types.Id,
    tag: ?Id,
    enumerators: []const c.ig_debug_enumerator,
) Error!void {
    const value = ctx.types.get(kind);
    const identity = value.enum_identity orelse return;
    const underlying = try integer(ctx, node, if (value.signed) types.int_type else types.unsigned_int, value);
    const ref = try valid(ctx, node, c.ig_debug_enum_type(
        ctx.module,
        (try name(ctx, tag)).ptr,
        underlying,
        enumerators.ptr,
        enumerators.len,
    ));
    try ctx.debug.?.enums.put(ctx.arena, identity, ref);
}

// NOTE: runs once every record that will be completed has been, and may describe further records.
pub fn completeRecords(ctx: *Context, node: u32) Error!void {
    const state = ctx.debug orelse return;
    var index: usize = 0;
    while (index < state.records.count()) : (index += 1) {
        const record = state.records.keys()[index];
        const ref = state.records.values()[index];
        if (!record.complete) continue;

        const members = try ctx.arena.alloc(c.ig_debug_member, record.fields.len);
        for (members, record.fields) |*member, field| {
            const bits: types.Bits = field.bits orelse .{ .shift = 0, .width = 0 };
            member.* = .{
                .name = (try name(ctx, field.name)).ptr,
                .type = try resolve(ctx, node, field.written, field.type),
                .bit_size = bits.width,
                .bit_offset = field.offset * 8 + bits.shift,
            };
        }
        try ctx.succeed(node, c.ig_debug_record_complete(ctx.module, ref, record.size, members.ptr, members.len));
    }
}

pub const Variable = struct {
    name: Id,
    type: types.Id,
    written: Ref = 0,
    // NOTE: counted from one, or zero for a local.
    parameter: u32 = 0,
    address: ?*c.ig_value = null,
    symbol: ?[:0]const u8 = null,
};

pub fn variable(ctx: *Context, node: u32, described: Variable) Error!void {
    if (ctx.debug == null) return;
    const current = ctx.function orelse return;
    const found = position(ctx, node) orelse return;
    const declared = c.ig_debug_variable{
        .name = (try name(ctx, described.name)).ptr,
        .type = try resolve(ctx, node, described.written, described.type),
        .file = found.file,
        .line = found.line,
        .column = 0,
        .scope = current.debug_scope,
        .parameter = described.parameter,
        .address = described.address,
        .symbol = if (described.symbol) |symbol| symbol.ptr else null,
    };
    try ctx.succeed(node, c.ig_builder_debug_variable(current.builder, &declared));
}

pub fn global(ctx: *Context, node: u32, id: Id, kind: types.Id, written: Ref, symbol: [:0]const u8) Error!void {
    if (ctx.debug == null) return;
    const found = position(ctx, node) orelse return;
    try ctx.succeed(node, c.ig_debug_global(
        ctx.module,
        (try name(ctx, id)).ptr,
        try resolve(ctx, node, written, kind),
        found.file,
        found.line,
        0,
        symbol.ptr,
    ));
}

// NOTE: a block that declares nothing needs no scope of its own.
pub fn declares(ctx: *Context, parts: []const u32) bool {
    for (parts) |part| {
        if (ctx.tag(part) == .declaration) return true;
    }
    return false;
}

// NOTE: returns the scope to go back to with `leaveScope`.
pub fn enterScope(ctx: *Context, node: u32) Error!u32 {
    const current = ctx.function.?;
    const outer = current.debug_scope;
    if (ctx.debug == null) return outer;
    const found = position(ctx, node) orelse return outer;
    const scope = c.ig_builder_debug_scope(current.builder, outer, found.file, found.line, 0);
    try ctx.succeed(node, c.ig_builder_set_debug_scope(current.builder, scope));
    current.debug_scope = scope;
    return outer;
}

pub fn leaveScope(ctx: *Context, node: u32, outer: u32) Error!void {
    const current = ctx.function.?;
    if (current.debug_scope == outer) return;
    try ctx.succeed(node, c.ig_builder_set_debug_scope(current.builder, outer));
    current.debug_scope = outer;
}

// NOTE: returns what was set before. What is built meanwhile is what a breakpoint goes past.
pub fn setPrologue(ctx: *Context, node: u32, prologue: bool) Error!bool {
    const current = ctx.function.?;
    const before = current.prologue;
    if (ctx.debug == null) return before;
    try ctx.succeed(node, c.ig_builder_set_prologue(current.builder, @intFromBool(prologue)));
    current.prologue = prologue;
    return before;
}
