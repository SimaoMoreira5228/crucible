const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const ast = @import("../parse/ast.zig");

const Context = context.Context;
const Error = context.Error;

pub const Kind = enum { constructor, destructor };

pub fn emit(
    ctx: *Context,
    node: u32,
    function_name: [:0]const u8,
    kind: Kind,
    priority: u16,
) Error!void {
    const ordinal = ctx.special_globals;
    ctx.special_globals += 1;
    const name = try std.fmt.allocPrintSentinel(
        ctx.arena,
        "__crucible_{s}.{d}",
        .{ @tagName(kind), ordinal },
        0,
    );
    const ty = try ctx.irType(node, types.long_type);
    const handle = try ctx.check(node, c.ig_global_new(ctx.module, name.ptr, ty, 0));
    try ctx.succeed(node, c.ig_global_set_alignment(handle, 8));
    try ctx.succeed(node, c.ig_global_set_linkage(handle, c.IG_LINKAGE_LOCAL));
    const array = switch (kind) {
        .constructor => ".init_array",
        .destructor => ".fini_array",
    };
    const section = if (priority == ast.default_priority)
        array
    else
        try std.fmt.allocPrintSentinel(ctx.arena, "{s}.{d:0>5}", .{ array, priority }, 0);
    try ctx.succeed(node, c.ig_global_set_section(handle, section.ptr));
    const initial = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    try ctx.succeed(node, c.ig_global_set_initializer(handle, &initial, initial.len));
    try ctx.succeed(node, c.ig_global_add_reloc(handle, 0, function_name.ptr, 0));
}
