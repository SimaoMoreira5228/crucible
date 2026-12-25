const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
const constant = @import("constant.zig");
const literal = @import("literal.zig");

const Context = context.Context;
const Error = context.Error;
const Id = @import("../lex/identifiers.zig").Id;

pub fn completeArray(ctx: *Context, initial: u32, kind: types.Id) Error!types.Id {
    const found = ctx.types.get(kind);
    if (found.kind != .array or found.count != null) return kind;
    const count: u64 = switch (ctx.tag(initial)) {
        .string => (try literal.string(ctx, initial)).len,
        .initializer_list => (try ctx.children(initial)).len,
        else => return ctx.fail(initial, "unsupported array initializer"),
    };
    return ctx.types.add(ctx.arena, .{ .kind = .array, .child = found.child, .count = count });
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
    result: std.ArrayList(Element) = .empty,

    // NOTE: takes items for the parts of `kind`. Without braces of its own it stops when it is full.
    fn fill(self: *Walk, kind: types.Id, base: u64, braced: bool) Error!void {
        const ctx = self.ctx;
        const found = ctx.types.get(kind);
        const length: u64 = if (found.kind == .array)
            found.count.?
        else if (found.record.?.is_union)
            @min(1, found.record.?.fields.len)
        else
            found.record.?.fields.len;

        var index: u64 = 0;
        while (self.at < self.items.len) {
            var item = self.items[self.at];
            if (ctx.tag(item) == .designation) {
                if (!braced) return;
                const pieces = try ctx.children(item);
                if (pieces.len != 2 or ctx.tag(pieces[0]) != .field_designator or found.kind != .record) {
                    return ctx.fail(item, "this designator is not supported yet");
                }
                const name = ctx.token(pieces[0]).id;
                index = for (found.record.?.fields, 0..) |field, position| {
                    if (field.name == name) break position;
                } else return ctx.fail(item, "no such member");
                item = pieces[1];
            } else if (index >= length) return;

            var part: types.Id = found.child;
            var offset: u64 = 0;
            var bits: ?types.Bits = null;
            if (found.kind == .array) {
                offset = index * ctx.types.size(part).?;
            } else {
                const field = found.record.?.fields[@intCast(index)];
                part = field.type;
                offset = field.offset;
                bits = field.bits;
            }
            if (try self.elided(item, part)) {
                try self.fill(part, base + offset, false);
            } else {
                try self.result.append(ctx.arena, .{ .node = item, .type = part, .offset = base + offset, .bits = bits });
                self.at += 1;
            }
            index += 1;
        }
    }

    fn elided(self: *Walk, item: u32, part: types.Id) Error!bool {
        const ctx = self.ctx;
        const found = ctx.types.get(part);
        if (found.kind != .array and found.kind != .record) return false;
        if (ctx.tag(item) == .initializer_list) return false;
        if (ctx.tag(item) == .string) return !(found.kind == .array and ctx.types.get(found.child).bits == 8);
        if (found.kind == .array) return true;
        // TODO: a constant is taken to start the members, anything else to be a whole struct.
        _ = constant.evaluate(ctx, item) catch |err| switch (err) {
            error.CompileFailed => return false,
            else => return err,
        };
        return true;
    }
};

fn encode(ctx: *Context, node: u32, kind: types.Id, bytes: []u8) Error!void {
    const found = ctx.types.get(kind);
    if (found.kind == .array and ctx.tag(node) == .string and ctx.types.get(found.child).bits == 8) {
        const text = try literal.string(ctx, node);
        const length = @min(text.len, bytes.len);
        @memcpy(bytes[0..length], text[0..length]);
        return;
    }
    if (found.kind == .array or found.kind == .record) {
        if (ctx.tag(node) != .initializer_list) return ctx.fail(node, "braces around this initializer are needed");
        for (try elements(ctx, node, kind)) |element| {
            if (element.bits) |bits| {
                var value = element.node;
                if (ctx.tag(value) == .initializer_list) value = (try ctx.children(value))[0];
                const result: u64 = @bitCast(constant.fit(ctx, element.type, (try constant.evaluate(ctx, value)).value));
                for (0..bits.width) |bit| {
                    const at = @as(usize, @intCast(element.offset)) * 8 + bits.shift + bit;
                    bytes[at / 8] |= @as(u8, @truncate((result >> @intCast(bit)) & 1)) << @intCast(at % 8);
                }
                continue;
            }
            const size: usize = @intCast(ctx.types.size(element.type).?);
            try encode(ctx, element.node, element.type, bytes[@intCast(element.offset)..][0..size]);
        }
        return;
    }
    var value = node;
    if (ctx.tag(node) == .initializer_list) value = (try ctx.children(node))[0];
    var result: u64 = 0;
    if (found.kind == .floating) {
        const number = try constant.floating(ctx, value);
        if (found.bits > 64) return ctx.fail(node, "long double is not supported yet");
        result = if (found.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(number)))) else @bitCast(number);
    } else {
        result = @bitCast(constant.fit(ctx, kind, (try constant.evaluate(ctx, value)).value));
    }
    for (bytes, 0..) |*byte, index| {
        byte.* = @truncate(result >> @intCast(index * 8));
    }
}

pub fn declare(
    ctx: *Context,
    node: u32,
    id: Id,
    declared: types.Id,
    specified: declaration.Specified,
    initial: ?u32,
) Error!void {
    var kind = declared;
    if (initial) |found| kind = try completeArray(ctx, found, kind);
    // NOTE: a second declaration of the same file scope name defines or repeats the first.
    const previous = if (ctx.function == null) ctx.symbols.get(id) else null;
    const external = specified.external and initial == null;
    if (previous != null and initial == null) return;

    const note = try ctx.note(node);
    var name = try ctx.linkName(id, note);
    if (ctx.function != null and !external) {
        name = try std.fmt.allocPrintSentinel(ctx.arena, "{s}.{d}", .{ name, ctx.strings }, 0);
        ctx.strings += 1;
    }
    const size = ctx.types.size(kind) orelse if (external) 1 else return ctx.fail(node, "a variable of incomplete type");

    var handle: *c.ig_global = undefined;
    if (previous != null and previous.?.storage == .global) {
        handle = previous.?.storage.global;
    } else {
        const byte = try ctx.irType(node, types.char_type);
        const ty = try ctx.check(node, c.ig_type_vector(ctx.context, @intCast(@max(size, 1)), byte, 0));
        handle = try ctx.check(node, c.ig_global_new(ctx.module, name.ptr, ty, @intFromBool(external)));
        try ctx.succeed(node, c.ig_global_set_alignment(handle, @max(ctx.types.alignment(kind), note.alignment)));
        if (specified.static) try ctx.succeed(node, c.ig_global_set_linkage(handle, c.IG_LINKAGE_LOCAL));
    }
    if (!external) {
        const bytes = try ctx.arena.alloc(u8, @intCast(@max(size, 1)));
        @memset(bytes, 0);
        if (initial) |found| try encode(ctx, found, kind, bytes[0..@intCast(size)]);
        try ctx.succeed(node, c.ig_global_set_initializer(handle, bytes.ptr, bytes.len));
    }
    try ctx.declare(id, .{ .type = kind, .storage = .{ .global = handle } });
}
