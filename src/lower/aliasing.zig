const std = @import("std");
const context = @import("context.zig");
const c = @import("ingot");

const Context = context.Context;
const Place = context.Place;

// NOTE: signedness shares a class, and so do all pointers. Character types get none, so they reach anything.
const Class = enum { pointer, int16, int32, int64, int128, float32, float64, extended };

pub const Classes = struct {
    numbers: [std.enums.values(Class).len]u32 = @splat(0),
};

fn classOf(ctx: *const Context, place: Place) ?Class {
    if (!ctx.strict_aliasing or !place.typed or place.punned) return null;
    const found = ctx.types.get(place.type);
    if (found.may_alias) return null;
    return switch (found.kind) {
        .pointer => .pointer,
        .integer => switch (found.bits) {
            16 => .int16,
            32 => .int32,
            64 => .int64,
            128 => .int128,
            else => null,
        },
        .floating => switch (found.bits) {
            32 => .float32,
            64 => .float64,
            80 => .extended,
            else => null,
        },
        else => null,
    };
}

pub fn mark(ctx: *Context, node: u32, access: *c.ig_value, place: Place) context.Error!void {
    const class = classOf(ctx, place) orelse return;
    const number = &ctx.alias_classes.numbers[@backingInt(class)];
    if (number.* == 0) number.* = c.ig_module_add_alias_class(ctx.module, @tagName(class), 0);
    try ctx.succeed(node, c.ig_value_set_alias_class(access, number.*));
}
