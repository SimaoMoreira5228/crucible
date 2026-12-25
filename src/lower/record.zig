const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const declaration = @import("declaration.zig");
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
    try ctx.rejectLayoutAttributes(node);
    var fields: std.ArrayList(types.Field) = .empty;
    var members: std.ArrayList(c.ig_member) = .empty;
    for (parts) |part| {
        if (ctx.tag(part) == .static_assert) continue;
        if (ctx.tag(part) != .member) return ctx.fail(part, "unsupported member");

        const inner = try ctx.children(part);
        const specified = try declaration.specifiers(ctx, inner);
        const declarators = inner[specified.count..];
        if (declarators.len == 0 and ctx.isRecord(specified.type)) {
            try addMember(ctx, part, &fields, &members, null, specified.type);
            continue;
        }
        for (declarators) |item| {
            const pieces = try ctx.children(item);
            if (pieces.len != 1 or ctx.tag(pieces[0]) != .declarator) return ctx.fail(item, "bit fields are not supported yet");
            const declared = try declaration.declarator(ctx, pieces[0], specified.type);
            try addMember(ctx, item, &fields, &members, declared.name, declared.type);
        }
    }

    const offsets = try ctx.arena.alloc(u64, members.items.len);
    var size: u64 = 0;
    var alignment: u32 = 1;
    const flags: u32 = if (record.is_union) c.IG_LAYOUT_UNION else 0;
    try ctx.succeed(node, c.ig_layout_compute(
        c.IG_TARGET_X86_64,
        members.items.ptr,
        members.items.len,
        flags,
        0,
        0,
        offsets.ptr,
        &size,
        &alignment,
    ));
    for (fields.items, offsets) |*field, bits| {
        field.offset = bits / 8;
    }
    record.fields = fields.items;
    record.size = size;
    record.alignment = alignment;
    record.complete = true;
}

fn addMember(
    ctx: *Context,
    node: u32,
    fields: *std.ArrayList(types.Field),
    members: *std.ArrayList(c.ig_member),
    name: ?Id,
    kind: types.Id,
) Error!void {
    const found = ctx.types.get(kind);
    // NOTE: a flexible array member takes no room.
    const flexible = found.kind == .array and found.count == null;
    const size = if (flexible) 0 else ctx.types.size(kind) orelse return ctx.fail(node, "a member of incomplete type");
    try fields.append(ctx.arena, .{ .name = name, .type = kind, .offset = 0 });
    try members.append(ctx.arena, .{
        .size = size,
        .alignment = ctx.types.alignment(kind),
        .explicit_alignment = 0,
        .bit_width = -1,
        .named = 1,
    });
}

pub const Member = struct {
    type: types.Id,
    offset: u64,
};

pub fn find(ctx: *Context, record: *const types.Record, name: Id) ?Member {
    for (record.fields) |field| {
        if (field.name) |found| {
            if (found == name) return .{ .type = field.type, .offset = field.offset };
            continue;
        }
        const inner = find(ctx, ctx.types.get(field.type).record.?, name) orelse continue;
        return .{ .type = inner.type, .offset = field.offset + inner.offset };
    }
    return null;
}

fn leaves(ctx: *Context, node: u32, kind: types.Id, base: u64, out: *std.ArrayList(c.ig_field)) Error!void {
    const found = ctx.types.get(kind);
    switch (found.kind) {
        .record => for (found.record.?.fields) |field| {
            try leaves(ctx, node, field.type, base + field.offset, out);
        },
        .array => {
            const stride = ctx.types.size(found.child).?;
            for (0..found.count orelse 0) |index| {
                try leaves(ctx, node, found.child, base + index * stride, out);
            }
        },
        else => try out.append(ctx.arena, .{ .type = try ctx.irType(node, kind), .offset = @intCast(base) }),
    }
}

pub fn layout(ctx: *Context, node: u32, kind: types.Id) Error!*const c.ig_struct {
    const record = ctx.types.get(kind).record.?;
    if (record.layout) |known| return @ptrCast(known);
    if (!record.complete) return ctx.fail(node, "an incomplete type passed by value");

    var fields: std.ArrayList(c.ig_field) = .empty;
    // NOTE: past 16 bytes the value goes in memory whatever it holds, so one field stands for all.
    if (record.size > 16) {
        try fields.append(ctx.arena, .{ .type = try ctx.irType(node, types.char_type), .offset = 0 });
    } else {
        try leaves(ctx, node, kind, 0, &fields);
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
