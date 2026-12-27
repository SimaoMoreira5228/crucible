const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const ast = @import("../parse/ast.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;

// NOTE: gives the declared name to the definition the string at token `target` names.
pub fn declare(ctx: *Context, node: u32, id: Id, target: u32, local: bool, note: ast.Note) Error!void {
    const symbol = ctx.symbols.get(id).?;
    const name = switch (symbol.storage) {
        .function => |found| found,
        .global => |found| found.name,
        else => return ctx.fail(node, "only a function or variable can be an alias"),
    };
    const weak = ctx.weak.swapRemove(id) or note.weak;

    var linkage: c.ig_linkage = c.IG_LINKAGE_EXPORTED;
    if (weak) linkage = c.IG_LINKAGE_WEAK;
    if (local) linkage = c.IG_LINKAGE_LOCAL;
    var visibility: c.ig_visibility = c.IG_VISIBILITY_DEFAULT;
    if (!local) {
        visibility = switch (symbol.visibility orelse ctx.default_visibility) {
            .default => c.IG_VISIBILITY_DEFAULT,
            .hidden => c.IG_VISIBILITY_HIDDEN,
            .protected => c.IG_VISIBILITY_PROTECTED,
        };
    }

    const target_name = try ctx.joinedStrings(target);
    const entry = try ctx.aliases.getOrPut(ctx.arena, name);
    if (entry.found_existing) {
        if (!std.mem.eql(u8, entry.value_ptr.target, target_name)) {
            return ctx.fail(node, "this alias already has another target");
        }
        return;
    }
    entry.value_ptr.* = .{ .target = target_name, .node = node };
    const status = c.ig_module_add_symbol_alias(ctx.module, name.ptr, target_name.ptr, linkage, visibility);
    if (status != c.IG_OK) return ctx.fail(node, "this alias is not valid");
}

pub fn isTarget(ctx: *const Context, name: []const u8) bool {
    for (ctx.aliases.values()) |alias| {
        if (std.mem.eql(u8, alias.target, name)) return true;
    }
    return false;
}

// NOTE: an alias can only name what this translation unit defines.
pub fn verifyTargets(ctx: *Context) Error!void {
    for (ctx.aliases.keys(), ctx.aliases.values()) |name, alias| {
        if (ctx.definitions.contains(name)) {
            return ctx.fail(alias.node, "an alias cannot also be defined");
        }
        var target: []const u8 = alias.target;
        var steps: usize = 0;
        while (ctx.aliases.get(target)) |next| : (steps += 1) {
            if (steps == ctx.aliases.count()) return ctx.fail(alias.node, "aliases form a cycle");
            target = next.target;
        }
        if (!ctx.definitions.contains(target)) {
            return ctx.fail(alias.node, "the target of an alias must be defined in this file");
        }
    }
}
