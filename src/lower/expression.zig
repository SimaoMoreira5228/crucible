const std = @import("std");
const aliasing = @import("aliasing.zig");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const vector = @import("vector.zig");
const complex = @import("complex.zig");
const constant = @import("constant.zig");
const literal = @import("literal.zig");
const declaration = @import("declaration.zig");
const call = @import("call.zig");
const record = @import("record.zig");
const operator = @import("operator.zig");
const conversion = @import("convert.zig");
const bitfield = @import("bitfield.zig");
const builtin = @import("builtin.zig");
const statement = @import("statement.zig");
const control = @import("control.zig");
const atomic = @import("atomic.zig");
const variable_array = @import("variable_array.zig");
const local = @import("local.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

pub const convert = conversion.convert;
pub const truth = conversion.truth;
pub const invert = conversion.invert;

fn builder(ctx: *Context) *c.ig_builder {
    return ctx.function.?.builder;
}

pub fn integer(ctx: *Context, node: u32, kind: types.Id, value: i128) Error!Value {
    const ty = try ctx.irType(node, kind);
    const fitted = constant.fit(ctx, kind, value);
    if (ctx.types.get(kind).bits <= 64) {
        const made = c.ig_const_int(builder(ctx), ty, @truncate(fitted));
        return .{ .type = kind, .value = try ctx.check(node, made) };
    }

    var bytes: [16]u8 = undefined;
    std.mem.writeInt(i128, &bytes, fitted, .little);
    const made = c.ig_const_int_bytes(builder(ctx), ty, &bytes, bytes.len);
    return .{ .type = kind, .value = try ctx.check(node, made) };
}

pub fn condition(ctx: *Context, node: u32) Error!*c.ig_value {
    // NOTE: a condition that C can evaluate is emitted as its result, so that the dead arm is dropped.
    if (try constantCondition(ctx, node)) |known| {
        const bit = c.ig_type_int(ctx.context, 1);
        return ctx.check(node, c.ig_const_int(builder(ctx), bit, @intFromBool(known)));
    }
    return truth(ctx, node, try rvalue(ctx, node));
}

// NOTE: null when the condition is only known at run time, or has effects that must still happen.
pub fn constantCondition(ctx: *Context, node: u32) Error!?bool {
    if (hasSideEffects(ctx, node)) return null;
    const known = constant.evaluate(ctx, node) catch |err| switch (err) {
        error.CompileFailed => return null,
        else => return err,
    };
    return known.value != 0;
}

// NOTE: evaluating a type name emits the lengths of its variable arrays, which must happen only once.
fn hasSideEffects(ctx: *Context, node: u32) bool {
    const size = ctx.tree.nodes.items(.size)[node];
    var index = node + 1 - size;
    while (index <= node) : (index += 1) {
        switch (ctx.tag(index)) {
            .assign, .postfix, .call, .statement_expression => return true,
            .unary => {
                const text = ctx.token(index).text;
                if (std.mem.eql(u8, text, "++") or std.mem.eql(u8, text, "--")) return true;
            },
            else => {},
        }
    }
    return false;
}

pub fn read(ctx: *Context, node: u32, place: Place) Error!Value {
    const b = builder(ctx);
    const secret = ctx.types.isSecret(place.type);
    if (place.bits != null) {
        const result = try bitfield.read(ctx, node, place);
        if (secret) if (result.value) |raw| try ctx.succeed(node, c.ig_mark_secret(b, raw));
        return result;
    }
    const found = ctx.types.get(place.type);
    const plain = ctx.types.plain(place.type);
    const flags: u32 = if (ctx.types.isVolatile(place.type)) c.IG_FLAG_VOLATILE else 0;
    switch (place.target) {
        .variable => |variable| {
            const value = c.ig_builder_use(b, variable) orelse
                return ctx.fail(node, "internal error: a variable has no value");
            if (found.kind == .pointer and found.gc_ref) try ctx.ensureGcStrategy(node);
            if (secret) try ctx.succeed(node, c.ig_mark_secret(b, value));
            return .{ .type = plain, .value = value, .bound = ctx.types.boundsOf(place.type) };
        },
        .address => |address| {
            // NOTE: arrays and functions turn into pointers where a value is wanted.
            if (found.kind == .array) {
                const qualifiers = found.qualifiers & (types.const_qualifier | types.volatile_qualifier | types.secret_qualifier);
                const child = try inheritQualifiers(ctx, found.child, qualifiers);
                return .{
                    .type = try ctx.types.pointer(ctx.arena, child),
                    .value = address,
                    .bound = found.count,
                    .range = place.range,
                    .punned = place.punned,
                };
            }
            if (found.kind == .function) return .{ .type = try ctx.types.pointer(ctx.arena, place.type), .value = address };
            if (found.kind == .record or found.kind == .complex) {
                return .{ .type = place.type, .value = address, .punned = place.punned };
            }
            if (found.atomic != null) {
                const result = try atomic.load(ctx, node, address, plain, c.IG_ORDERING_SEQ_CST);
                if (secret) if (result.value) |raw| try ctx.succeed(node, c.ig_mark_secret(b, raw));
                return result;
            }
            const ty = try ctx.irType(node, plain);
            var loaded: *c.ig_value = undefined;
            if (found.kind == .pointer and found.gc_ref) {
                const strategy = ctx.function.?.gc_strategy;
                loaded = if (strategy != null and strategy.?.load != null)
                    try ctx.check(node, c.ig_gc_load_ref(b, address))
                else
                    try ctx.check(node, c.ig_load(b, ty, address, 0, flags));
            } else {
                loaded = try ctx.check(node, c.ig_load(b, ty, address, 0, flags));
            }
            if (!(found.kind == .pointer and found.gc_ref)) try aliasing.mark(ctx, node, loaded, place);
            if (secret) try ctx.succeed(node, c.ig_mark_secret(b, loaded));
            return .{
                .type = plain,
                .value = loaded,
                .bound = ctx.types.boundsOf(place.type),
                .object_address = if (found.kind == .vector) address else null,
                .object_qualifiers = if (found.kind == .vector) found.qualifiers else 0,
            };
        },
    }
}

pub fn write(ctx: *Context, node: u32, place: Place, value: Value) Error!Value {
    return store(ctx, node, place, value, false);
}

pub fn initializeWrite(ctx: *Context, node: u32, place: Place, value: Value) Error!Value {
    return store(ctx, node, place, value, true);
}

fn store(ctx: *Context, node: u32, place: Place, value: Value, initializing: bool) Error!Value {
    if (!initializing and ctx.types.hasConstSubobject(place.type)) {
        return ctx.fail(node, "cannot modify a const-qualified object or an object containing a const-qualified member");
    }
    if (place.bits != null) return bitfield.write(ctx, node, place, value);
    const converted = try convert(ctx, node, value, ctx.types.plain(place.type));
    const b = builder(ctx);
    const flags: u32 = if (ctx.types.isVolatile(place.type)) c.IG_FLAG_VOLATILE else 0;
    const found = ctx.types.get(place.type);
    const gc_ref = found.kind == .pointer and found.gc_ref;
    if (gc_ref) try ctx.ensureGcStrategy(node);
    switch (place.target) {
        .variable => |variable| try ctx.succeed(node, c.ig_builder_def(b, variable, converted.value)),
        .address => |address| if (ctx.isRecord(place.type)) {
            try copy(ctx, node, address, converted.value.?, ctx.types.size(place.type).?);
        } else if (ctx.types.get(place.type).atomic != null) {
            try atomic.store(ctx, node, address, converted, c.IG_ORDERING_SEQ_CST);
        } else if (gc_ref and ctx.function.?.gc_strategy != null and
            ctx.function.?.gc_strategy.?.store != null)
        {
            _ = try ctx.check(node, c.ig_gc_store_ref(b, address, converted.value.?));
        } else {
            const stored = try ctx.check(node, c.ig_store(b, address, converted.value, 0, flags));
            try aliasing.mark(ctx, node, stored, place);
        },
    }
    return converted;
}

// NOTE: `memcpy` or `memset`, which INGOT expects the C library to provide.
pub fn memory(ctx: *Context, node: u32, name: [*:0]const u8, to: *c.ig_value, from: *c.ig_value, size: u64) Error!void {
    const length = try integer(ctx, node, types.unsigned_long, @intCast(size));
    var arguments = [_]?*c.ig_value{ to, from, length.value };
    const result = c.ig_type_ptr(ctx.context);
    _ = try ctx.check(node, c.ig_call_symbol(builder(ctx), name, result, &arguments, arguments.len, c.IG_CC_C));
}

fn copy(ctx: *Context, node: u32, to: *c.ig_value, from: *c.ig_value, size: u64) Error!void {
    try memory(ctx, node, "memcpy", to, from, size);
}

pub fn offset(ctx: *Context, node: u32, base: *c.ig_value, bytes: u64) Error!*c.ig_value {
    if (bytes == 0) return base;
    const amount = try integer(ctx, node, types.long_type, @intCast(bytes));
    return ctx.check(node, c.ig_ptradd(builder(ctx), base, amount.value, 0));
}

pub fn globalPlace(ctx: *Context, node: u32, kind: types.Id, global: *c.ig_global) Error!Place {
    const address = try ctx.check(node, c.ig_global_addr(builder(ctx), global));
    return .{ .type = kind, .target = .{ .address = address } };
}

fn isFunctionName(name: []const u8) bool {
    return std.mem.eql(u8, name, "__func__") or std.mem.eql(u8, name, "__FUNCTION__") or std.mem.eql(u8, name, "__PRETTY_FUNCTION__");
}

// NOTE: `bytes` ends in the zero that C gives a string.
pub fn stringGlobal(ctx: *Context, node: u32, bytes: []const u8, alignment: u32) Error!context.Global {
    var name: [32]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&name, ".Lstr{d}", .{ctx.strings}, 0) catch unreachable;
    ctx.strings += 1;

    const byte = try ctx.irType(node, types.char_type);
    const ty = try ctx.check(node, c.ig_type_vector(ctx.context, @intCast(bytes.len), byte, 0));
    const global = try ctx.check(node, c.ig_global_new(ctx.module, text.ptr, ty, 0));
    try ctx.succeed(node, c.ig_global_set_initializer(global, bytes.ptr, bytes.len));
    try ctx.succeed(node, c.ig_global_set_const(global, 1));
    try ctx.succeed(node, c.ig_global_set_alignment(global, alignment));
    try ctx.succeed(node, c.ig_global_set_linkage(global, c.IG_LINKAGE_LOCAL));
    return .{ .handle = global, .name = try ctx.arena.dupeSentinel(u8, text, 0) };
}

fn stringPlace(ctx: *Context, node: u32, text: literal.String) Error!Place {
    const global = try stringGlobal(ctx, node, text.bytes, text.width);
    const kind = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = text.element, .count = text.count() });
    return globalPlace(ctx, node, kind, global.handle);
}

pub fn lvalue(ctx: *Context, node: u32) Error!Place {
    switch (ctx.tag(node)) {
        .identifier => {
            try ctx.referenced.put(ctx.arena, ctx.token(node).id, {});
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse {
                if (!isFunctionName(ctx.token(node).text)) return ctx.undeclared(node);
                const name = try ctx.arena.dupeSentinel(u8, ctx.function.?.name, 0);
                const bytes = name.ptr[0 .. name.len + 1];
                return stringPlace(ctx, node, .{ .bytes = bytes, .element = types.char_type, .width = 1 });
            };
            switch (symbol.storage) {
                .variable => |variable| return .{ .type = symbol.type, .target = .{ .variable = variable } },
                .local => |address| return .{ .type = symbol.type, .target = .{ .address = address } },
                .global => |global| return globalPlace(ctx, node, symbol.type, global.handle),
                .function, .type_name, .constant => return ctx.fail(node, "not something that can be assigned to"),
            }
        },
        .unary => {
            const half = std.mem.trim(u8, ctx.token(node).text, "_");
            if (std.mem.eql(u8, half, "real") or std.mem.eql(u8, half, "imag")) {
                return complexPart(ctx, node, half[0] == 'i');
            }
            if (!std.mem.eql(u8, ctx.token(node).text, "*")) return ctx.fail(node, "not something that can be assigned to");
            const pointer = try rvalue(ctx, (try ctx.children(node))[0]);
            return dereference(ctx, node, pointer);
        },
        .index => {
            const parts = try ctx.children(node);
            var base = try rvalue(ctx, parts[0]);
            const index = try rvalue(ctx, parts[1]);
            if (vector.is(ctx, base.type)) base = try vector.lane(ctx, node, base);
            if (ctx.check_bounds and ctx.types.get(base.type).kind == .pointer and ctx.types.isInteger(index.type)) {
                const count = base.bound orelse
                    return ctx.fail(node, "bounds check requires a statically known array bound or ingot::bounds parameter annotation");
                try checkBounds(ctx, node, index, count);
            }
            var element = try operator.apply(ctx, node, "+", base, index);
            element.punned = base.punned or index.punned;
            // NOTE: an offset of nothing gives the base back, which the bound is not about.
            if (base.range) |range| {
                if (element.value != base.value) try ctx.succeed(node, c.ig_value_set_inrange(element.value, range));
            }
            return dereference(ctx, node, element);
        },
        .string => {
            return stringPlace(ctx, node, try literal.string(ctx, node));
        },
        .member_access => return member(ctx, node),
        .compound_literal => return local.compoundLiteral(ctx, node),
        .generic => return lvalue(ctx, try generic(ctx, node)),
        else => return ctx.fail(node, "not something that can be assigned to"),
    }
}

fn complexPart(ctx: *Context, node: u32, second: bool) Error!Place {
    var place = try lvalue(ctx, (try ctx.children(node))[0]);
    if (!complex.is(ctx, place.type) or place.target != .address) {
        if (second or !ctx.types.isArithmetic(place.type)) return ctx.fail(node, "not something that can be assigned to");
        return place;
    }
    const value = Value{ .type = place.type, .value = place.target.address };
    place.type = try inheritQualifiers(ctx, complex.partType(ctx, place.type), ctx.types.get(place.type).qualifiers);
    place.target = .{ .address = try complex.address(ctx, node, value, second) };
    return place;
}

fn member(ctx: *Context, node: u32) Error!Place {
    const parts = try ctx.children(node);
    var base: Value = undefined;
    if (std.mem.eql(u8, ctx.token(node).text, "->")) {
        const place = try dereference(ctx, node, try rvalue(ctx, parts[0]));
        base = try read(ctx, node, place);
    } else {
        base = try rvalue(ctx, parts[0]);
    }
    const found = ctx.types.get(base.type);
    if (found.kind != .record) return ctx.fail(node, "only a struct or union has members");
    const name = ctx.token(parts[1]).id;
    const field = record.find(ctx, found.record.?, name) orelse return ctx.fail(node, "no such member");
    const address = try offset(ctx, node, base.value.?, field.offset);
    const qualifiers = found.qualifiers & (types.const_qualifier | types.volatile_qualifier | types.secret_qualifier);
    const kind = try inheritQualifiers(ctx, field.type, qualifiers);
    var range: ?u32 = null;
    const declared = ctx.types.get(field.type);
    if (declared.kind == .array) {
        const size = if (field.last) null else ctx.types.size(field.type);
        range = if (size) |some| std.math.cast(u32, some) orelse c.IG_INRANGE_END else c.IG_INRANGE_END;
    }
    const holder = found.record.?;
    const punned = base.punned or found.may_alias or holder.is_union or holder.may_alias;
    return .{
        .type = kind,
        .bits = field.bits,
        .range = range,
        .punned = punned,
        .typed = true,
        .target = .{ .address = address },
    };
}

fn inheritQualifiers(ctx: *Context, id: types.Id, qualifiers: u8) Error!types.Id {
    if (qualifiers == 0) return id;
    const value = ctx.types.get(id);
    if (value.kind != .array) return ctx.types.qualified(ctx.arena, id, qualifiers);
    var array = value;
    array.child = try inheritQualifiers(ctx, value.child, qualifiers);
    return ctx.types.add(ctx.arena, array);
}

fn dereference(ctx: *Context, node: u32, pointer: Value) Error!Place {
    const found = ctx.types.get(pointer.type);
    if (found.kind != .pointer) return ctx.fail(node, "only a pointer can be dereferenced");
    if (ctx.check_null) {
        _ = try ctx.check(node, c.ig_check_null(builder(ctx), pointer.value, context.trap_null));
    }
    return .{ .type = found.child, .punned = pointer.punned, .typed = true, .target = .{ .address = pointer.value.? } };
}

fn checkBounds(ctx: *Context, node: u32, index: Value, count: u64) Error!void {
    if (count > std.math.maxInt(i64)) return ctx.fail(node, "array bound is too large for a bounds check");
    const bits = ctx.types.get(index.type).bits;
    const index_type = if (bits > 64) types.unsigned_int128 else types.unsigned_long;
    const converted = try convert(ctx, node, index, index_type);
    const length = try integer(ctx, node, index_type, @intCast(count));
    _ = try ctx.check(
        node,
        c.ig_check_bounds(builder(ctx), converted.value, length.value, context.trap_bounds),
    );
}

pub fn rvalue(ctx: *Context, node: u32) Error!Value {
    const b = builder(ctx);
    switch (ctx.tag(node)) {
        .number, .character => {
            if (ctx.tag(node) == .number and literal.isImaginary(ctx.token(node).text)) {
                const found = try literal.float(ctx, node);
                if (found.type == types.long_double) return ctx.fail(node, "_Complex long double is not supported yet");
                const ty = try ctx.irType(node, found.type);
                const part = try ctx.check(node, c.ig_const_float(b, ty, found.value));
                return complex.imaginary(ctx, node, found.type, part);
            }
            if (ctx.tag(node) == .number and literal.isFloating(ctx.token(node).text)) {
                const found = try literal.float(ctx, node);
                const ty = try ctx.irType(node, found.type);
                if (ctx.isExtended(found.type)) {
                    return .{ .type = found.type, .value = try ctx.extendedConstant(node, found.wide) };
                }
                return .{ .type = found.type, .value = try ctx.check(node, c.ig_const_float(b, ty, found.value)) };
            }
            const found = try literal.integer(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        .identifier => {
            const symbol = ctx.symbols.get(ctx.token(node).id) orelse {
                const text = ctx.token(node).text;
                if (isFunctionName(text)) return read(ctx, node, try lvalue(ctx, node));
                // NOTE: constants that C23 makes keywords.
                if (std.mem.eql(u8, text, "true")) return integer(ctx, node, types.bool_type, 1);
                if (std.mem.eql(u8, text, "false")) return integer(ctx, node, types.bool_type, 0);
                if (std.mem.eql(u8, text, "nullptr")) {
                    const kind = try ctx.types.pointer(ctx.arena, types.void_type);
                    return .{ .type = kind, .value = try ctx.check(node, c.ig_const_null(b, try ctx.irType(node, kind))) };
                }
                return ctx.undeclared(node);
            };
            if (symbol.storage == .constant) return integer(ctx, node, symbol.type, symbol.storage.constant);
            if (symbol.storage == .function) return call.address(ctx, node, symbol);
            return read(ctx, node, try lvalue(ctx, node));
        },
        .string, .index, .member_access, .compound_literal => return read(ctx, node, try lvalue(ctx, node)),
        .generic => return rvalue(ctx, try generic(ctx, node)),
        .label_address => {
            const id = ctx.token((try ctx.children(node))[0]).id;
            const position = std.mem.findScalar(Id, ctx.function.?.addressed_labels.items, id).?;
            const number = try integer(ctx, node, types.unsigned_long, @intCast(position + 1));
            return convert(ctx, node, number, try ctx.types.pointer(ctx.arena, types.void_type));
        },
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
        .call => {
            if (try constant.chosenExpression(ctx, node)) |chosen| return rvalue(ctx, chosen);
            return call.lower(ctx, node);
        },
        .types_compatible => {
            const found = try constant.evaluate(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        .statement_expression => return statement.blockValue(ctx, (try ctx.children(node))[0]),
        .va_arg => {
            const parts = try ctx.children(node);
            const list = try rvalue(ctx, parts[0]);
            const kind = try declaration.typeName(ctx, parts[1]);
            if (ctx.types.get(list.type).kind != .pointer) return ctx.fail(node, "not a va_list");
            // NOTE: `...` promotes these, so the promoted type is read and then converted.
            const passed = if (kind == types.float_type)
                types.double_type
            else if (ctx.types.isInteger(kind) and ctx.types.get(kind).bits < 32)
                ctx.types.promote(kind)
            else
                kind;
            const result = if (ctx.isRecord(kind))
                c.ig_va_arg_struct(b, try record.layout(ctx, node, kind), list.value)
            else if (vector.is(ctx, kind))
                return ctx.fail(node, "va_arg of a vector is not supported yet")
            else
                c.ig_va_arg(b, try ctx.irType(node, passed), list.value);
            const value = Value{ .type = passed, .value = try ctx.check(node, result) };
            if (passed == kind) return .{ .type = kind, .value = value.value };
            return conversion.convert(ctx, node, value, kind);
        },
        .offset_of => {
            const found = try constant.evaluate(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        .size_of, .align_of => {
            if (ctx.tag(node) == .size_of) {
                const operand = (try ctx.children(node))[0];
                const named = ctx.tag(operand) == .type_name;
                const kind = if (named) try declaration.typeName(ctx, operand) else try typeOf(ctx, operand);
                if (variable_array.isVariable(ctx, kind)) {
                    return .{ .type = types.unsigned_long, .value = try variable_array.size(ctx, node, kind) };
                }
                if (named) {
                    if (ctx.types.size(kind)) |known| return integer(ctx, node, types.unsigned_long, @intCast(known));
                }
            }
            const found = try constant.evaluate(ctx, node);
            return integer(ctx, node, found.type, found.value);
        },
        else => return ctx.fail(node, "this expression is not supported yet"),
    }
}

pub fn generic(ctx: *Context, node: u32) Error!u32 {
    const parts = try ctx.children(node);
    var controlling = ctx.types.plain(try typeOf(ctx, parts[0]));
    const found = ctx.types.get(controlling);
    if (found.kind == .array) controlling = try ctx.types.pointer(ctx.arena, found.child);
    var fallback: ?u32 = null;
    for (parts[1..]) |association| {
        const inner = try ctx.children(association);
        if (inner.len == 1) {
            fallback = inner[0];
        } else if (ctx.types.same(controlling, try declaration.typeName(ctx, inner[0]))) {
            return inner[1];
        }
    }
    return fallback orelse ctx.fail(node, "no association matches");
}

// NOTE: the type of an expression that is not evaluated, found by lowering it into a block nothing reaches.
pub fn typeOf(ctx: *Context, node: u32) Error!types.Id {
    if (ctx.function == null) {
        ctx.function = try scratch(ctx, node);
        defer ctx.function = null;
        return typeOf(ctx, node);
    }
    const function = ctx.function.?;
    const outer = function.current.?;
    const terminated = function.terminated;
    control.at(ctx, try control.newBlock(ctx, node));
    const kind = switch (ctx.tag(node)) {
        .identifier, .member_access, .index, .string, .compound_literal => try placeType(ctx, node),
        .unary => if (std.mem.eql(u8, ctx.token(node).text, "*")) (try lvalue(ctx, node)).type else (try rvalue(ctx, node)).type,
        else => (try rvalue(ctx, node)).type,
    };
    try ctx.succeed(node, c.ig_builder_unreachable(function.builder));
    control.at(ctx, outer);
    function.terminated = terminated;
    return kind;
}

// NOTE: the type before an array or function turns into a pointer.
fn placeType(ctx: *Context, node: u32) Error!types.Id {
    if (ctx.tag(node) == .identifier) {
        if (ctx.symbols.get(ctx.token(node).id)) |symbol| return symbol.type;
        if (!isFunctionName(ctx.token(node).text)) return (try rvalue(ctx, node)).type;
    }
    return (try lvalue(ctx, node)).type;
}

fn scratch(ctx: *Context, node: u32) Error!*context.Function {
    if (ctx.scratch) |found| return found;
    const module = try ctx.check(node, c.ig_module_new(ctx.context, "scratch"));
    const nothing = c.ig_type_void(ctx.context);
    const emitted = try ctx.check(node, c.ig_func_new(module, "scratch", c.IG_CC_C, null, 0, nothing));
    const function = try ctx.arena.create(context.Function);
    function.* = .{
        .builder = try ctx.check(node, c.ig_builder_new(emitted)),
        .name = "",
        .result = types.void_type,
    };
    function.current = try ctx.check(node, c.ig_block_new(function.builder));
    function.entry = function.current;
    ctx.scratch = function;
    return function;
}
