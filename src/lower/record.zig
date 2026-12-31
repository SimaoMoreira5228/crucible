const std = @import("std");
const complex = @import("complex.zig");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
const constant = @import("constant.zig");
const debug = @import("debug.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;

fn newRecord(ctx: *Context, is_union: bool) Error!types.Id {
    const record = try ctx.arena.create(types.Record);
    record.* = .{ .is_union = is_union };
    return ctx.types.add(ctx.arena, .{ .kind = .record, .record = record });
}

// NOTE: `scope` is the mark of the innermost block, which decides whether a tag is new or refers out.
pub fn specifier(ctx: *Context, node: u32, scope: usize, alone: bool) Error!types.Id {
    const is_union = std.mem.eql(u8, ctx.token(node).text, "union");
    var parts = try ctx.children(node);
    var tag: ?Id = null;
    if (parts.len > 0 and ctx.tag(parts[0]) == .name) {
        tag = ctx.token(parts[0]).id;
        parts = parts[1..];
    }
    const defining = parts.len > 0 or isEmptyDefinition(ctx, node, tag != null);

    var kind: ?types.Id = null;
    if (tag) |id| {
        // NOTE: `struct s;` and a definition make a new type unless this scope already has the tag.
        const local = ctx.declaredSince(scope, id);
        if (local or !(defining or alone)) kind = ctx.tags.get(id);
    }
    if (kind == null) {
        kind = try newRecord(ctx, is_union);
        ctx.types.get(kind.?).record.?.tag = tag;
        if (tag) |id| try ctx.declareTag(id, kind.?);
    }
    const record = ctx.types.get(kind.?).record orelse return ctx.fail(node, "the tag names a different kind of type");
    if (record.is_union != is_union) return ctx.fail(node, "the tag names a different kind of type");
    if (!defining) return kind.?;
    if (record.complete) return ctx.fail(node, "redefinition of a struct or union");
    try define(ctx, node, record, parts);
    return kind.?;
}

fn isEmptyDefinition(ctx: *const Context, node: u32, tagged: bool) bool {
    const first = ctx.tree.nodes.items(.token)[node] + 1 + @as(u32, @intFromBool(tagged));
    return first < ctx.tokens.len and ctx.tokens[first].is(.l_brace);
}

fn define(ctx: *Context, node: u32, record: *types.Record, parts: []const u32) Error!void {
    const note = try ctx.note(node);
    var fields: std.ArrayList(types.Field) = .empty;
    var members: std.ArrayList(c.ig_member) = .empty;
    for (parts) |part| {
        if (ctx.tag(part) == .static_assert) {
            try constant.staticAssert(ctx, part);
            continue;
        }
        if (ctx.tag(part) != .member) return ctx.fail(part, "unsupported member");

        const inner = try ctx.children(part);
        const specified = try declaration.specifiers(ctx, inner);
        const declarators = inner[specified.count..];
        if (declarators.len == 0 and ctx.types.get(specified.type).kind == .record) {
            var attributes = try ctx.note(part);
            attributes.alignment = @max(attributes.alignment, specified.alignment);
            const kind = try declaration.overaligned(ctx, specified.type, attributes.alignment);
            try addMember(ctx, part, &fields, &members, .{ .kind = kind }, null, attributes);
            continue;
        }
        for (declarators) |item| {
            const pieces = try ctx.children(item);
            var width: ?u8 = null;
            var name: ?Id = null;
            var kind = specified.type;
            var written = specified.written;
            for (pieces) |piece| {
                if (ctx.tag(piece) == .declarator) {
                    const declared = try declaration.declarator(ctx, piece, specified.type, specified.written);
                    name = declared.name;
                    kind = declared.type;
                    written = declared.written;
                } else {
                    const value = try constant.evaluate(ctx, (try ctx.children(piece))[0]);
                    if (value.value < 0 or value.value > 64) return ctx.fail(piece, "invalid bit field width");
                    width = @intCast(value.value);
                }
            }
            var attributes = try ctx.note(item);
            attributes.alignment = @max(attributes.alignment, specified.alignment);
            var attributed = try declaration.attributed(ctx, item, kind);
            if (attributed != kind) written = 0;
            if (width == null) attributed = try declaration.overaligned(ctx, attributed, attributes.alignment);
            const member = Declared{ .name = name, .kind = attributed, .written = written };
            try addMember(ctx, item, &fields, &members, member, width, attributes);
        }
    }

    const offsets = try ctx.arena.alloc(u64, members.items.len);
    var size: u64 = 0;
    var alignment: u32 = 1;
    var flags: u32 = if (record.is_union) c.IG_LAYOUT_UNION else 0;
    if (note.packed_layout) flags |= c.IG_LAYOUT_PACKED;
    try ctx.succeed(node, c.ig_layout_compute(
        c.IG_TARGET_X86_64,
        members.items.ptr,
        members.items.len,
        flags,
        note.alignment,
        ctx.packAlignment(node),
        offsets.ptr,
        &size,
        &alignment,
    ));
    var kept: std.ArrayList(types.Field) = .empty;
    var unnamed: std.ArrayList(types.Span) = .empty;
    for (fields.items, members.items, offsets) |*field, member, bit| {
        field.offset = bit / 8;
        if (field.bits) |*found| found.shift = @intCast(bit % 8);
        if (member.named != 0) {
            try kept.append(ctx.arena, field.*);
        } else if (field.bits) |found| {
            // NOTE: one of zero width takes part in passing only in a union.
            const counts = found.width != 0 or (record.is_union and size != 0);
            if (counts) try unnamed.append(ctx.arena, .{ .offset = field.offset, .bytes = @max(byteSpan(found), 1) });
        }
    }
    record.fields = kept.items;
    record.unnamed_bits = unnamed.items;
    record.size = size;
    record.alignment = alignment;
    record.complete = true;
    record.may_alias = note.may_alias;
}

fn byteSpan(bits: types.Bits) u8 {
    return @intCast((@as(u16, bits.shift) + bits.width + 7) / 8);
}

const Declared = struct {
    name: ?Id = null,
    kind: types.Id,
    written: debug.Ref = 0,
};

fn addMember(
    ctx: *Context,
    node: u32,
    fields: *std.ArrayList(types.Field),
    members: *std.ArrayList(c.ig_member),
    declared: Declared,
    width: ?u8,
    note: @import("../parse/ast.zig").Note,
) Error!void {
    const name = declared.name;
    const kind = declared.kind;
    const found = ctx.types.get(kind);
    // NOTE: a flexible array member takes no room.
    const flexible = found.kind == .array and found.count == null and found.length == null;
    if (found.length != null) return ctx.fail(node, "variable length members are not supported");
    var element = kind;
    while (ctx.types.get(element).kind == .array) element = ctx.types.get(element).child;
    if (ctx.types.get(element).kind == .complex) _ = try ctx.irType(node, element);
    const size = if (flexible) 0 else ctx.types.size(kind) orelse return ctx.fail(node, "a member of incomplete type");
    if (width != null and ctx.types.isFloating(kind)) return ctx.fail(node, "a bit field has an integer type");
    const bits: ?types.Bits = if (width) |some| .{ .shift = 0, .width = some } else null;
    try fields.append(ctx.arena, .{ .name = name, .type = kind, .offset = 0, .bits = bits, .written = declared.written });
    // NOTE: under `#pragma pack` gcc ignores `packed` on a bit field. Without it such a field may straddle its
    // unit, which INGOT only lets it do when the unit given is wider than the field can reach.
    const is_packed = note.packed_layout and (width == null or ctx.packAlignment(node) == 0);
    const straddles = is_packed and width != null;
    try members.append(ctx.arena, .{
        .size = if (straddles) 16 else size,
        .alignment = if (is_packed) 1 else ctx.types.alignment(kind),
        .explicit_alignment = note.alignment,
        .bit_width = if (width) |some| some else -1,
        .named = @intFromBool(width == null or name != null),
    });
}

pub const Member = struct {
    type: types.Id,
    offset: u64,
    bits: ?types.Bits,
    // NOTE: nothing in the record comes after it, so programs may use it to reach past its declared size.
    last: bool,
};

pub fn find(ctx: *Context, record: *const types.Record, name: Id) ?Member {
    for (record.fields, 0..) |field, index| {
        const last = record.is_union or index + 1 == record.fields.len;
        if (field.name) |found| {
            if (found == name) return .{ .type = field.type, .offset = field.offset, .bits = field.bits, .last = last };
            continue;
        }
        const inner = find(ctx, ctx.types.get(field.type).record.?, name) orelse continue;
        return .{ .type = inner.type, .offset = field.offset + inner.offset, .bits = inner.bits, .last = last and inner.last };
    }
    return null;
}

fn holdsVector(ctx: *const Context, kind: types.Id) bool {
    const found = ctx.types.get(kind);
    switch (found.kind) {
        .vector => return true,
        .array => return holdsVector(ctx, found.child),
        .record => for (found.record.?.fields) |field| {
            if (holdsVector(ctx, field.type)) return true;
        },
        else => {},
    }
    return false;
}

pub fn isOneWideVector(ctx: *const Context, kind: types.Id) bool {
    const found = ctx.types.get(kind);
    switch (found.kind) {
        .vector => return ctx.types.size(kind) == 32,
        .array => return found.count == 1 and isOneWideVector(ctx, found.child),
        .record => {
            for (found.record.?.fields) |field| {
                if (!isOneWideVector(ctx, field.type)) return false;
            }
            return found.record.?.fields.len != 0;
        },
        else => return false,
    }
}

fn leaves(ctx: *Context, node: u32, kind: types.Id, base: u64, out: *std.ArrayList(c.ig_field)) Error!void {
    const found = ctx.types.get(kind);
    switch (found.kind) {
        .record => {
            for (found.record.?.fields) |field| {
                if (field.bits) |bits| {
                    try integerBytes(ctx, node, base + field.offset, byteSpan(bits), out);
                    continue;
                }
                try leaves(ctx, node, field.type, base + field.offset, out);
            }
            for (found.record.?.unnamed_bits) |span| {
                try integerBytes(ctx, node, base + span.offset, span.bytes, out);
            }
        },
        .array => {
            const stride = ctx.types.size(found.child).?;
            for (0..found.count orelse 0) |index| {
                try leaves(ctx, node, found.child, base + index * stride, out);
            }
        },
        .complex => {
            const part = complex.partType(ctx, kind);
            for (0..2) |index| try leaves(ctx, node, part, base + index * ctx.types.size(part).?, out);
        },
        // NOTE: INGOT takes no struct field wider than 8 bytes, so `__int128` is given as its two words.
        .integer => if (found.bits == 128) {
            const word = try ctx.irType(node, types.unsigned_long);
            for (0..2) |index| try out.append(ctx.arena, .{ .type = word, .offset = @intCast(base + index * 8) });
        } else try out.append(ctx.arena, .{ .type = try ctx.irType(node, kind), .offset = @intCast(base) }),
        else => try out.append(ctx.arena, .{ .type = try ctx.irType(node, kind), .offset = @intCast(base) }),
    }
}

const EmptyArrays = struct {
    integer: [2]bool = .{ false, false },
    misaligned: bool = false,

    // NOTE: gcc gives an array of no elements the class of one, in the eightbyte it starts inside.
    fn find(self: *EmptyArrays, ctx: *const Context, kind: types.Id, base: u64) void {
        const found = ctx.types.get(kind);
        switch (found.kind) {
            .array => {
                if (found.count == 0) {
                    if (base % 8 == 0) return;
                    if (holdsInteger(ctx, found.child)) self.integer[base / 8] = true;
                    if (base % ctx.types.alignment(ctx.types.plain(found.child)) != 0) self.misaligned = true;
                    return;
                }
                const stride = ctx.types.size(found.child).?;
                for (0..found.count orelse 0) |index| self.find(ctx, found.child, base + index * stride);
            },
            .record => for (found.record.?.fields) |field| {
                self.find(ctx, field.type, base + field.offset);
            },
            else => {},
        }
    }
};

fn holdsInteger(ctx: *const Context, kind: types.Id) bool {
    const found = ctx.types.get(kind);
    switch (found.kind) {
        .floating, .complex => return false,
        .array => return holdsInteger(ctx, found.child),
        .record => {
            for (found.record.?.fields) |field| {
                if (holdsInteger(ctx, field.type)) return true;
            }
            return false;
        },
        else => return true,
    }
}

// NOTE: INGOT takes no field outside the struct, so what an empty array adds is put inside it.
fn emptyArrayFields(
    ctx: *Context,
    node: u32,
    kind: types.Id,
    size: u64,
    out: *std.ArrayList(c.ig_field),
) Error!void {
    var found: EmptyArrays = .{};
    found.find(ctx, kind, 0);
    for (found.integer, 0..) |integer, word| {
        if (integer) try integerBytes(ctx, node, word * 8, 1, out);
    }
    // NOTE: a misaligned field sends the whole struct to memory, and needs three bytes to be put in.
    if (found.misaligned and size >= 3) {
        try out.append(ctx.arena, .{ .type = try ctx.irType(node, types.short_type), .offset = 1 });
    }
}

// NOTE: classification only needs to know which bytes hold integers.
fn integerBytes(ctx: *Context, node: u32, offset: u64, count: u8, out: *std.ArrayList(c.ig_field)) Error!void {
    const byte = try ctx.irType(node, types.char_type);
    for (0..count) |index| {
        try out.append(ctx.arena, .{ .type = byte, .offset = @intCast(offset + index) });
    }
}

// NOTE: a complex value is classified as the struct of its two parts.
fn complexLayout(ctx: *Context, node: u32, kind: types.Id) Error!*const c.ig_struct {
    _ = try ctx.irType(node, kind);
    const slot = &ctx.complex_layouts[@intFromBool(ctx.types.get(kind).bits == 128)];
    if (slot.*) |known| return known;
    var fields: std.ArrayList(c.ig_field) = .empty;
    try leaves(ctx, node, kind, 0, &fields);
    const name: [*:0]const u8 = if (ctx.types.get(kind).bits == 128) "complex.double" else "complex.float";
    const made = try ctx.check(node, c.ig_module_add_struct(
        ctx.module,
        name,
        @intCast(ctx.types.size(kind).?),
        ctx.types.alignment(kind),
        fields.items.ptr,
        fields.items.len,
    ));
    slot.* = made;
    return made;
}

pub fn layout(ctx: *Context, node: u32, kind: types.Id) Error!*const c.ig_struct {
    if (complex.is(ctx, kind)) return complexLayout(ctx, node, kind);
    const record = ctx.types.get(kind).record.?;
    if (record.layout) |known| return @ptrCast(known);
    if (!record.complete) return ctx.fail(node, "an incomplete type passed by value");
    // NOTE: such a struct travels in vector registers, which its layout cannot say yet.
    if (record.size <= 16 and holdsVector(ctx, kind)) {
        return ctx.fail(node, "a small struct or union holding a vector cannot be passed by value yet");
    }
    if (ctx.avx2 and record.size == 32 and isOneWideVector(ctx, kind)) {
        return ctx.fail(node, "a struct or union wrapping a 256-bit vector cannot be passed by value yet");
    }

    var fields: std.ArrayList(c.ig_field) = .empty;
    // NOTE: past 16 bytes the value goes in memory whatever it holds, so one field stands for all.
    if (record.size > 16) {
        try fields.append(ctx.arena, .{ .type = try ctx.irType(node, types.char_type), .offset = 0 });
    } else {
        try leaves(ctx, node, kind, 0, &fields);
        try emptyArrayFields(ctx, node, kind, record.size, &fields);
    }
    const name = try std.fmt.allocPrintSentinel(ctx.arena, "record.{d}", .{ctx.records}, 0);
    ctx.records += 1;
    const made = try ctx.check(node, c.ig_module_add_struct(
        ctx.module,
        name.ptr,
        @intCast(record.size),
        record.alignment,
        fields.items.ptr,
        fields.items.len,
    ));
    record.layout = made;
    return made;
}
