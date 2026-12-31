const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const ast = @import("../parse/ast.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
const constant = @import("constant.zig");
const real = @import("real.zig");
const complex = @import("complex.zig");
const literal = @import("literal.zig");
const address = @import("address.zig");
const record = @import("record.zig");
const expression = @import("expression.zig");
const debug = @import("debug.zig");

const Context = context.Context;
const Error = context.Error;
const Id = @import("../lex/identifiers.zig").Id;

// NOTE: a string initializing a character array may have braces of its own.
pub fn unbraced(ctx: *Context, initial: u32, kind: types.Id) Error!u32 {
    if (ctx.types.get(kind).kind != .array or ctx.tag(initial) != .initializer_list) return initial;
    const items = try ctx.children(initial);
    return if (items.len == 1 and try holds(ctx, kind, items[0])) items[0] else initial;
}

// NOTE: whether `node` is a string literal that initializes the array `kind` element by element.
pub fn holds(ctx: *Context, kind: types.Id, node: u32) Error!bool {
    const found = ctx.types.get(kind);
    if (found.kind != .array or ctx.tag(node) != .string or !ctx.types.isInteger(found.child)) return false;
    const text = try literal.string(ctx, node);
    return ctx.types.size(found.child).? == text.width;
}

pub fn completeArray(ctx: *Context, initial: u32, kind: types.Id) Error!types.Id {
    const found = ctx.types.get(kind);
    if (found.kind != .array or found.count != null) return kind;
    var count: u64 = 0;
    const node = try unbraced(ctx, initial, kind);
    if (ctx.tag(node) == .string) {
        count = (try literal.string(ctx, node)).count();
    } else if (ctx.tag(initial) == .initializer_list) {
        const stride = ctx.types.size(found.child) orelse return ctx.fail(initial, "array of an incomplete type");
        for (try elements(ctx, initial, kind)) |element| {
            count = @max(count, element.offset / @max(stride, 1) + 1);
        }
    } else return ctx.fail(initial, "unsupported array initializer");
    var complete = found;
    complete.count = count;
    return ctx.types.add(ctx.arena, complete);
}

pub const Element = struct {
    node: u32,
    type: types.Id,
    offset: u64,
    bits: ?types.Bits = null,
};

pub fn elements(ctx: *Context, node: u32, kind: types.Id) Error![]const Element {
    var walk = Walk{ .ctx = ctx, .items = try ctx.children(node) };
    try walk.fill(kind, 0, true);
    if (walk.at < walk.items.len) return ctx.fail(walk.items[walk.at], "too many initializers");
    return walk.result.items;
}

const Walk = struct {
    ctx: *Context,
    items: []const u32,
    at: usize = 0,
    // NOTE: the designator of the item at `at` has chosen the member that is now being walked into.
    designated: bool = false,
    result: std.ArrayList(Element) = .empty,

    // NOTE: takes items for the parts of `kind`. Without braces of its own it stops when it is full.
    fn fill(self: *Walk, kind: types.Id, base: u64, braced: bool) Error!void {
        const ctx = self.ctx;
        const found = ctx.types.get(kind);
        const length: u64 = if (found.kind == .array or found.kind == .vector)
            found.count orelse std.math.maxInt(u32)
        else if (found.record.?.is_union)
            @min(1, found.record.?.fields.len)
        else
            found.record.?.fields.len;

        var index: u64 = 0;
        while (self.at < self.items.len) {
            var item = self.items[self.at];
            if (self.designated) {
                const pieces = try ctx.children(item);
                item = pieces[pieces.len - 1];
                if (index >= length) return;
            } else if (ctx.tag(item) == .designation) {
                if (!braced) return;
                const pieces = try ctx.children(item);
                if (pieces.len < 2) return ctx.fail(item, "this designator is not supported yet");
                if (ctx.tag(pieces[0]) == .field_designator and found.kind == .record) {
                    const name = ctx.token(pieces[0]).id;
                    index = for (found.record.?.fields, 0..) |field, position| {
                        if (field.name == name) break position;
                    } else return ctx.fail(item, "no such member");
                } else if (ctx.tag(pieces[0]) == .index_designator and (found.kind == .array or found.kind == .vector)) {
                    const position = (try constant.evaluate(ctx, (try ctx.children(pieces[0]))[0])).value;
                    if (position < 0 or position >= length) return ctx.fail(item, "designator out of range");
                    index = @intCast(position);
                } else if (ctx.tag(pieces[0]) == .range_designator and found.kind == .array and pieces.len == 2) {
                    const ends = try ctx.children(pieces[0]);
                    const first = (try constant.evaluate(ctx, ends[0])).value;
                    const last = (try constant.evaluate(ctx, ends[1])).value;
                    if (first < 0 or last < first or last >= length) return ctx.fail(item, "designator out of range");
                    const stride = ctx.types.size(found.child).?;
                    if (try self.elided(pieces[1], found.child)) return ctx.fail(item, "a range of unbraced aggregates is not supported yet");
                    var position: u64 = @intCast(first);
                    while (position < last) : (position += 1) {
                        try self.result.append(ctx.arena, .{ .node = pieces[1], .type = found.child, .offset = base + position * stride, .bits = null });
                    }
                    index = position;
                } else return ctx.fail(item, "this designator is not supported yet");
                item = pieces[pieces.len - 1];
                if (pieces.len > 2) {
                    var part: types.Id = found.child;
                    var offset = base;
                    var bits: ?types.Bits = null;
                    if ((found.kind == .array or found.kind == .vector)) {
                        offset += index * ctx.types.size(part).?;
                    } else {
                        const field = found.record.?.fields[@intCast(index)];
                        part = field.type;
                        offset += field.offset;
                        bits = field.bits;
                    }
                    for (pieces[1 .. pieces.len - 1]) |designator| {
                        const inner = ctx.types.get(part);
                        if (ctx.tag(designator) == .field_designator and inner.kind == .record) {
                            const field = record.find(ctx, inner.record.?, ctx.token(designator).id) orelse
                                return ctx.fail(designator, "no such member");
                            part = field.type;
                            offset += field.offset;
                            bits = field.bits;
                        } else if (ctx.tag(designator) == .index_designator and inner.kind == .array) {
                            const position = (try constant.evaluate(ctx, (try ctx.children(designator))[0])).value;
                            if (position < 0 or position >= inner.count.?) return ctx.fail(designator, "designator out of range");
                            part = inner.child;
                            offset += @as(u64, @intCast(position)) * ctx.types.size(part).?;
                        } else return ctx.fail(designator, "this designator is not supported yet");
                    }
                    try self.result.append(ctx.arena, .{ .node = item, .type = part, .offset = offset, .bits = bits });
                    self.at += 1;
                    index += 1;
                    continue;
                }
            } else if (index >= length) return;

            var part: types.Id = found.child;
            var offset: u64 = 0;
            var bits: ?types.Bits = null;
            if ((found.kind == .array or found.kind == .vector)) {
                offset = index * ctx.types.size(part).?;
            } else {
                const field = found.record.?.fields[@intCast(index)];
                part = field.type;
                offset = field.offset;
                bits = field.bits;
            }
            if (try self.elided(item, part)) {
                self.designated = ctx.tag(self.items[self.at]) == .designation;
                try self.fill(part, base + offset, false);
                self.designated = false;
            } else {
                try self.result.append(ctx.arena, .{ .node = item, .type = part, .offset = base + offset, .bits = bits });
                self.at += 1;
                self.designated = false;
            }
            index += 1;
        }
    }

    fn elided(self: *Walk, item: u32, part: types.Id) Error!bool {
        const ctx = self.ctx;
        const found = ctx.types.get(part);
        if (found.kind != .array and found.kind != .record) return false;
        if (ctx.tag(item) == .initializer_list) return false;
        if (ctx.tag(item) == .string) return !try holds(ctx, part, item);
        if (found.kind == .array) return true;
        return !try self.isWhole(item, found.record.?);
    }

    // NOTE: an expression of the struct's own type initializes all of it, anything else its first members.
    fn isWhole(self: *Walk, item: u32, wanted: *const types.Record) Error!bool {
        const ctx = self.ctx;
        const kind = switch (ctx.tag(item)) {
            .number, .character => return false,
            // NOTE: the common case, which needs no lowering to be typed.
            .identifier => if (ctx.symbols.get(ctx.token(item).id)) |symbol| symbol.type else try expression.typeOf(ctx, item),
            else => try expression.typeOf(ctx, item),
        };
        return ctx.types.get(kind).record == wanted;
    }
};

const Image = struct {
    bytes: []u8,
    relocations: std.ArrayList(Relocation) = .empty,
};

const Relocation = struct {
    offset: u32,
    symbol: [:0]const u8,
    addend: i64,

    fn before(_: void, left: Relocation, right: Relocation) bool {
        return left.offset < right.offset;
    }
};

// NOTE: a later initializer overrides what an earlier one put in the same place.
fn forget(image: *Image, at: usize, size: usize) void {
    var kept: usize = 0;
    for (image.relocations.items) |relocation| {
        if (relocation.offset < at + size and relocation.offset + 8 > at) continue;
        image.relocations.items[kept] = relocation;
        kept += 1;
    }
    image.relocations.items.len = kept;
}

fn encode(ctx: *Context, initial: u32, kind: types.Id, image: *Image, at: usize) Error!void {
    const node = try unbraced(ctx, initial, kind);
    const found = ctx.types.get(kind);
    const size: usize = @intCast(ctx.types.size(kind) orelse 0);
    if (try holds(ctx, kind, node)) {
        const text = try literal.string(ctx, node);
        const length = @min(text.bytes.len, size);
        @memcpy(image.bytes[at..][0..length], text.bytes[0..length]);
        return;
    }
    if (found.kind == .array or found.kind == .record or found.kind == .vector) {
        var list = node;
        if (ctx.tag(list) == .compound_literal) list = (try ctx.children(list))[1];
        if (ctx.tag(list) != .initializer_list) return ctx.fail(node, "braces around this initializer are needed");
        for (try elements(ctx, list, kind)) |element| {
            const offset = at + @as(usize, @intCast(element.offset));
            if (element.bits) |bits| {
                var value = element.node;
                if (ctx.tag(value) == .initializer_list) value = (try ctx.children(value))[0];
                const number = try real.convert(ctx, node, try real.evaluate(ctx, value), element.type);
                const result: u128 = @bitCast(number.integer);
                for (0..bits.width) |bit| {
                    const to = offset * 8 + bits.shift + bit;
                    const mask = @as(u8, 1) << @intCast(to % 8);
                    // NOTE: a later designator of the same member replaces the earlier value.
                    image.bytes[to / 8] &= ~mask;
                    if ((result >> @intCast(bit)) & 1 != 0) image.bytes[to / 8] |= mask;
                }
                continue;
            }
            const part = try completeArray(ctx, element.node, element.type);
            try encode(ctx, element.node, part, image, offset);
        }
        return;
    }

    forget(image, at, size);
    var value = node;
    if (ctx.tag(node) == .initializer_list) value = (try ctx.children(node))[0];
    var result: u128 = 0;
    if (found.kind == .complex) {
        const half = size / 2;
        for (try complex.initializer(ctx, value, kind), 0..) |part, index| {
            const bits: u64 = if (half == 4) @as(u32, @bitCast(@as(f32, @floatCast(part)))) else @bitCast(part);
            for (image.bytes[at + index * half ..][0..half], 0..) |*byte, offset| byte.* = @truncate(bits >> @intCast(offset * 8));
        }
        return;
    }
    if (found.kind == .floating) {
        _ = try ctx.irType(node, kind);
        const number = try real.convert(ctx, node, try real.evaluate(ctx, value), kind);
        if (ctx.isExtended(kind)) {
            const bytes = number.wide.bytes();
            @memcpy(image.bytes[at..][0..bytes.len], &bytes);
            return;
        }
        result = if (found.bits == 32)
            @as(u32, @bitCast(@as(f32, @floatCast(number.narrow))))
        else
            @as(u64, @bitCast(number.narrow));
    } else if (try real.isReal(ctx, value)) {
        const number = try real.convert(ctx, node, try real.evaluate(ctx, value), kind);
        result = @bitCast(number.integer);
    } else if (found.kind == .boolean) {
        const constant_address = try address.evaluate(ctx, value);
        var addend = constant_address.addend;
        // NOTE: pointer arithmetic is carried out wide, and an address is its low 64 bits.
        if (ctx.types.get(constant_address.type).kind == .pointer) addend &= std.math.maxInt(u64);
        result = @intFromBool(constant_address.symbol != null or addend != 0);
    } else {
        const constant_address = try address.evaluate(ctx, value);
        if (constant_address.symbol) |symbol| {
            if (size != 8) return ctx.fail(node, "an address does not fit");
            const addend: i64 = @truncate(constant_address.addend);
            const relocation = Relocation{ .offset = @intCast(at), .symbol = symbol, .addend = addend };
            return image.relocations.append(ctx.arena, relocation);
        }
        result = @bitCast(if (found.kind == .pointer) constant_address.addend else constant.fit(ctx, kind, constant_address.addend));
    }
    for (image.bytes[at..][0..size], 0..) |*byte, index| {
        byte.* = @truncate(result >> @intCast(index * 8));
    }
}

// NOTE: the bytes an object needs, which the initializer of a flexible array member adds to.
fn extent(ctx: *Context, initial: u32, kind: types.Id, size: u64) Error!u64 {
    const found = ctx.types.get(kind);
    if (found.kind != .record or ctx.tag(initial) != .initializer_list) return size;
    const fields = found.record.?.fields;
    if (fields.len == 0) return size;
    const last = ctx.types.get(fields[fields.len - 1].type);
    if (last.kind != .array or last.count != null) return size;

    var end = size;
    for (try elements(ctx, initial, kind)) |element| {
        if (element.offset < fields[fields.len - 1].offset) continue;
        const part = try completeArray(ctx, element.node, element.type);
        end = @max(end, element.offset + (ctx.types.size(part) orelse 0));
    }
    return end;
}

pub const Attributes = struct {
    external: bool = false,
    thread_local: bool = false,
    weak: bool = false,
    local: bool = false,
    visibility: ?ast.Visibility = null,
    alignment: u32 = 0,
    section: ?u32 = null,
};

pub fn define(
    ctx: *Context,
    node: u32,
    name: [:0]const u8,
    kind: types.Id,
    attributes: Attributes,
    initial: ?u32,
) Error!context.Global {
    var size: usize = @intCast(ctx.types.size(kind) orelse
        if (attributes.external) 1 else return ctx.fail(node, "a variable of incomplete type"));
    if (initial) |found| size = @intCast(try extent(ctx, found, kind, size));
    const byte = try ctx.irType(node, types.char_type);
    const ty = try ctx.check(node, c.ig_type_vector(ctx.context, @intCast(@max(size, 1)), byte, 0));
    const handle = try ctx.check(node, c.ig_global_new(ctx.module, name.ptr, ty, @intFromBool(attributes.external)));
    const result = context.Global{ .handle = handle, .name = name };
    if (attributes.thread_local) try ctx.succeed(node, c.ig_global_set_thread_local(handle, 1));
    if (attributes.weak) try ctx.succeed(node, c.ig_global_set_linkage(handle, c.IG_LINKAGE_WEAK));
    if (attributes.external) return result;
    try ctx.definitions.put(ctx.arena, name, {});
    if (attributes.section) |token| {
        const section = try ctx.joinedStrings(token);
        if (c.ig_global_set_section(handle, section.ptr) != c.IG_OK) {
            return ctx.fail(node, "a variable cannot be placed in this section");
        }
    }
    if (attributes.section == null and ctx.types.isReadOnly(kind)) {
        try ctx.succeed(node, c.ig_global_set_const(handle, 1));
    }
    const visibility = attributes.visibility orelse ctx.default_visibility;
    try declaration.applyGlobalVisibility(ctx, node, handle, visibility, attributes.local);

    const alignment = @max(ctx.types.alignment(kind), attributes.alignment);
    try ctx.succeed(node, c.ig_global_set_alignment(handle, alignment));
    if (attributes.local) try ctx.succeed(node, c.ig_global_set_linkage(handle, c.IG_LINKAGE_LOCAL));
    var image = Image{ .bytes = try ctx.arena.alloc(u8, @max(size, 1)) };
    @memset(image.bytes, 0);
    if (initial) |found| try encode(ctx, found, kind, &image, 0);
    try ctx.succeed(node, c.ig_global_set_initializer(handle, image.bytes.ptr, image.bytes.len));
    std.mem.sort(Relocation, image.relocations.items, {}, Relocation.before);
    for (image.relocations.items) |relocation| {
        const symbol = relocation.symbol.ptr;
        try ctx.succeed(node, c.ig_global_add_reloc(handle, relocation.offset, symbol, relocation.addend));
    }
    return result;
}

// NOTE: a `constexpr` integer is its value, and takes no storage.
pub fn constantObject(ctx: *Context, id: Id, kind: types.Id, initial: u32) Error!void {
    const value = (try real.convert(ctx, initial, try real.evaluate(ctx, initial), kind)).integer;
    try ctx.declare(id, .{ .type = kind, .storage = .{ .constant = value } });
}

pub fn declare(
    ctx: *Context,
    node: u32,
    id: Id,
    declared: types.Id,
    specified: declaration.Specified,
    initial: ?u32,
    written: debug.Ref,
) Error!void {
    var kind = declared;
    if (initial) |found| kind = try completeArray(ctx, found, kind);
    var note = try ctx.note(node);
    // NOTE: INGOT has no common symbols; a weak definition links the same while every one has the same size.
    if (note.common and initial == null and !specified.external) note.weak = true;
    if (specified.constant and ctx.types.isInteger(kind) and note.section == null) {
        if (initial) |found| return constantObject(ctx, id, kind, found);
    }
    const external = specified.external and initial == null;
    if (note.cleanup != null) {
        return ctx.fail(node, "cleanup applies only to automatic variables");
    }
    if (note.constructor != null or note.destructor != null) {
        return ctx.fail(node, "constructor and destructor apply only to functions");
    }
    const previous = ctx.symbols.get(id);
    const inherited = if (previous) |found| found.visibility else null;
    const visibility = note.visibility orelse inherited orelse ctx.pragmaVisibility(node);
    const section = note.section orelse if (previous) |found| found.section else null;
    if (section != null and specified.thread_local) {
        return ctx.fail(node, "section on a thread local variable is not supported yet");
    }
    // NOTE: a tentative definition completes an `extern` declaration but never replaces a definition.
    if (ctx.function == null and initial == null and ctx.symbols.contains(id)) {
        if (note.weak) {
            try ctx.weak.put(ctx.arena, id, node);
            const prior = ctx.symbols.get(id).?;
            if (prior.storage == .global) {
                try ctx.succeed(
                    node,
                    c.ig_global_set_linkage(prior.storage.global.handle, c.IG_LINKAGE_WEAK),
                );
            }
        }
        if (ctx.defined.contains(id) and note.section != null and previous.?.section == null) {
            return ctx.fail(node, "section must be given where the variable is first defined");
        }
        if (external or ctx.defined.contains(id)) return;
    }
    if (ctx.function == null and !external) try ctx.defined.put(ctx.arena, id, {});

    var name = try ctx.linkName(id, note);
    if (ctx.function != null and !external) {
        name = try std.fmt.allocPrintSentinel(ctx.arena, "{s}.{d}", .{ name, ctx.strings }, 0);
        ctx.strings += 1;
    }
    // NOTE: the initializer may refer to the object it initializes.
    const local = specified.static;
    if (note.weak) try ctx.weak.put(ctx.arena, id, node);
    const thread_local = specified.thread_local;
    const forward = try define(ctx, node, name, kind, .{
        .external = true,
        .thread_local = thread_local,
        .weak = note.weak,
    }, null);
    try ctx.declare(id, .{
        .type = kind,
        .storage = .{ .global = forward },
        .visibility = visibility,
        .section = section,
    });
    if (external) return;
    const weak = ctx.weak.swapRemove(id);
    const attributes = Attributes{
        .local = local,
        .alignment = note.alignment,
        .thread_local = thread_local,
        .weak = weak,
        .visibility = visibility,
        .section = section,
    };
    _ = try define(ctx, node, name, kind, attributes, initial);
    const spelled = if (kind == declared) written else 0;
    if (ctx.function == null) return debug.global(ctx, node, id, kind, spelled, name);
    try debug.variable(ctx, node, .{ .name = id, .type = kind, .written = spelled, .symbol = name });
}
