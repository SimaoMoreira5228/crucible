const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const ast = @import("../parse/ast.zig");
const conventions_mod = @import("callconv.zig");
const gc_mod = @import("gc.zig");

const Context = context.Context;
const Error = context.Error;

pub fn applySecret(ctx: *Context, node: u32, kind: types.Id, note: ast.Note) Error!types.Id {
    if (!note.secret) return kind;
    const found = ctx.types.get(kind);
    if (found.kind == .void or found.kind == .function or found.kind == .record) {
        return ctx.fail(node, "ingot::secret applies only to scalar or array objects and parameters");
    }
    if (found.kind == .array) {
        var current = found.child;
        while (ctx.types.get(current).kind == .array) current = ctx.types.get(current).child;
        const leaf = ctx.types.get(current).kind;
        if (leaf == .void or leaf == .function or leaf == .record) {
            return ctx.fail(node, "ingot::secret applies only to scalar or array objects and parameters");
        }
    }
    return ctx.types.withSecret(ctx.arena, kind);
}

pub fn applyConvention(ctx: *Context, node: u32, kind: types.Id, note: ast.Note) Error!types.Id {
    if (note.preserve_none and note.preserve_most) {
        return ctx.fail(node, "conflicting preserve_none and preserve_most attributes");
    }
    if ((note.preserve_none or note.preserve_most) and note.convention != null) {
        return ctx.fail(node, "conflicting calling convention attributes");
    }
    var result = kind;
    const preserves = note.preserve_none or note.preserve_most;
    if (preserves or note.convention != null) {
        var convention: types.CallingConvention = undefined;
        var name: ?[]const u8 = null;
        if (note.convention) |index| {
            if (index >= ctx.tokens.len or ctx.tokens[index].kind != .identifier) {
                return ctx.fail(node, "invalid ingot::callconv name");
            }
            const raw = ctx.tokens[index].text;
            const target = conventions_mod.hostTarget() orelse
                return ctx.fail(node, "custom calling conventions are not supported on this target");
            if (conventions_mod.find(ctx.conventions, raw, target) == null) {
                return ctx.fail(node, try std.fmt.allocPrint(
                    ctx.arena,
                    "calling convention {s} is not declared for {s}",
                    .{ raw, target.name() },
                ));
            }
            convention = .custom;
            name = try ctx.arena.dupe(u8, raw);
        } else if (note.preserve_none) {
            convention = .preserve_none;
        } else {
            convention = .preserve_most;
        }
        const found = ctx.types.get(result);
        if (found.kind == .function) {
            var value = found;
            value.convention = convention;
            value.convention_name = name;
            result = try ctx.types.add(ctx.arena, value);
        } else if (found.kind == .pointer and ctx.types.get(found.child).kind == .function) {
            var pointee = ctx.types.get(found.child);
            pointee.convention = convention;
            pointee.convention_name = name;
            var pointer = found;
            pointer.child = try ctx.types.add(ctx.arena, pointee);
            result = try ctx.types.add(ctx.arena, pointer);
        } else if (convention == .custom) {
            return ctx.fail(node, "ingot::callconv applies only to functions or function pointers");
        } else {
            return ctx.fail(node, "preserve_none and preserve_most apply only to functions or function pointers");
        }
    }
    try validateConventionType(ctx, node, result);
    return result;
}

fn applyGcRefValue(ctx: *Context, node: u32, kind: types.Id) Error!types.Id {
    const value = ctx.types.get(kind);
    switch (value.kind) {
        .pointer => {
            var copy = value;
            copy.gc_ref = true;
            return ctx.types.add(ctx.arena, copy);
        },
        .array => {
            var copy = value;
            copy.child = try applyGcRefValue(ctx, node, value.child);
            return ctx.types.add(ctx.arena, copy);
        },
        else => return ctx.fail(node, "ingot::gc_ref applies only to pointer objects and parameters"),
    }
}

pub fn applyGcRef(ctx: *Context, node: u32, kind: types.Id, note: ast.Note) Error!types.Id {
    if (!note.gc_ref) return kind;
    if (ctx.gc_strategies.len == 0) {
        return ctx.fail(node, "ingot::gc_ref requires a declared GC strategy");
    }
    const found = ctx.types.get(kind);
    if (found.kind == .function) {
        var value = found;
        value.child = try applyGcRefValue(ctx, node, found.child);
        return ctx.types.add(ctx.arena, value);
    }
    return applyGcRefValue(ctx, node, kind);
}

pub fn gcName(ctx: *Context, node: u32, note: ast.Note) Error!?[]const u8 {
    const index = note.gc orelse return null;
    if (index >= ctx.tokens.len) return ctx.fail(node, "invalid ingot::gc name");
    const token = ctx.tokens[index];
    var name = token.text;
    if (token.kind == .string) {
        if (name.len < 2) return ctx.fail(node, "expected a GC strategy name in ingot::gc");
        name = name[1 .. name.len - 1];
    }
    if (name.len == 0) return ctx.fail(node, "expected a GC strategy name in ingot::gc");
    if (gc_mod.find(ctx.gc_strategies, name) == null) {
        return ctx.fail(node, try std.fmt.allocPrint(ctx.arena, "GC strategy {s} is not declared", .{name}));
    }
    return try ctx.arena.dupe(u8, name);
}

pub fn validateConventionType(ctx: *Context, node: u32, kind: types.Id) Error!void {
    const found = ctx.types.get(kind);
    if (found.kind == .function) return validateConventionSignature(ctx, node, found);
    if (found.kind == .pointer) {
        const pointee = ctx.types.get(found.child);
        if (pointee.kind == .function) return validateConventionSignature(ctx, node, pointee);
    }
}

fn validateConventionSignature(ctx: *Context, node: u32, signature: types.Type) Error!void {
    switch (signature.convention) {
        .c => return,
        .preserve_none, .preserve_most => return validatePreserveSignature(ctx, node, signature),
        .custom => return validateCustomSignature(ctx, node, signature),
    }
}

fn validatePreserveSignature(ctx: *Context, node: u32, signature: types.Type) Error!void {
    if (signature.variadic or signature.unprototyped) {
        return ctx.fail(node, "preserve_none and preserve_most do not support variadic or unprototyped functions");
    }
    if (signature.child != types.void_type) {
        const result = ctx.types.get(signature.child);
        switch (result.kind) {
            .boolean => {},
            .integer => if (!conventionIntegerWidth(result.bits)) {
                return ctx.fail(node, "preserve_none and preserve_most require a supported scalar result width");
            },
            .floating => if (result.bits != 32 and result.bits != 64) {
                return ctx.fail(node, "preserve_none and preserve_most require a supported floating result width");
            },
            .pointer => {},
            else => return ctx.fail(node, "preserve_none and preserve_most require a scalar or void result"),
        }
    }
    var integers: usize = 0;
    var floats: usize = 0;
    for (signature.parameters) |parameter| {
        const kind = ctx.types.get(parameter);
        switch (kind.kind) {
            .pointer => {
                integers += 1;
                if (integers > 6) return ctx.fail(node, "preserve_none and preserve_most support at most six integer arguments");
            },
            .boolean => {
                integers += 1;
                if (integers > 6) return ctx.fail(node, "preserve_none and preserve_most support at most six integer arguments");
            },
            .integer => {
                if (!conventionIntegerWidth(kind.bits)) {
                    return ctx.fail(node, "preserve_none and preserve_most require supported scalar argument widths");
                }
                integers += 1;
                if (integers > 6) return ctx.fail(node, "preserve_none and preserve_most support at most six integer arguments");
            },
            .floating => {
                if (kind.bits != 32 and kind.bits != 64) {
                    return ctx.fail(node, "preserve_none and preserve_most require supported floating argument widths");
                }
                floats += 1;
                if (floats > 8) return ctx.fail(node, "preserve_none and preserve_most support at most eight floating arguments");
            },
            else => return ctx.fail(node, "preserve_none and preserve_most require scalar or pointer parameters"),
        }
    }
}

fn validateCustomSignature(ctx: *Context, node: u32, signature: types.Type) Error!void {
    const name = signature.convention_name orelse
        return ctx.fail(node, "internal error: custom calling convention without a name");
    const target = conventions_mod.hostTarget() orelse
        return ctx.fail(node, "custom calling conventions are not supported on this target");
    const definition = conventions_mod.find(ctx.conventions, name, target) orelse
        return ctx.fail(node, try std.fmt.allocPrint(
            ctx.arena,
            "calling convention {s} is not declared for {s}",
            .{ name, target.name() },
        ));
    if (signature.variadic or signature.unprototyped) {
        return ctx.fail(node, try std.fmt.allocPrint(
            ctx.arena,
            "calling convention {s} does not support variadic or unprototyped functions",
            .{name},
        ));
    }
    if (signature.child != types.void_type) {
        const result = ctx.types.get(signature.child);
        var class: conventions_mod.RegisterClass = undefined;
        switch (result.kind) {
            .boolean, .pointer => class = .gpr,
            .integer => {
                if (!conventionIntegerWidth(result.bits)) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} requires a supported scalar result width",
                        .{name},
                    ));
                }
                class = .gpr;
            },
            .floating => {
                if (result.bits != 32 and result.bits != 64) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} requires a supported floating result width",
                        .{name},
                    ));
                }
                class = .fpr;
            },
            else => return ctx.fail(node, try std.fmt.allocPrint(
                ctx.arena,
                "calling convention {s} requires a scalar or void result",
                .{name},
            )),
        }
        if (!conventions_mod.hasReturnRegister(definition, class)) {
            return ctx.fail(node, try std.fmt.allocPrint(
                ctx.arena,
                "calling convention {s} has no {s} return register",
                .{ name, if (class == .gpr) "integer" else "floating" },
            ));
        }
    }
    var integers: usize = 0;
    var floats: usize = 0;
    for (signature.parameters) |parameter| {
        const kind = ctx.types.get(parameter);
        switch (kind.kind) {
            .pointer, .boolean => {
                integers += 1;
                if (integers > definition.args.len) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} accepts at most {d} integer arguments",
                        .{ name, definition.args.len },
                    ));
                }
            },
            .integer => {
                if (!conventionIntegerWidth(kind.bits)) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} requires supported scalar argument widths",
                        .{name},
                    ));
                }
                integers += 1;
                if (integers > definition.args.len) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} accepts at most {d} integer arguments",
                        .{ name, definition.args.len },
                    ));
                }
            },
            .floating => {
                if (kind.bits != 32 and kind.bits != 64) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} requires supported floating argument widths",
                        .{name},
                    ));
                }
                floats += 1;
                if (floats > definition.fp_args.len) {
                    return ctx.fail(node, try std.fmt.allocPrint(
                        ctx.arena,
                        "calling convention {s} accepts at most {d} floating arguments",
                        .{ name, definition.fp_args.len },
                    ));
                }
            },
            else => return ctx.fail(node, try std.fmt.allocPrint(
                ctx.arena,
                "calling convention {s} requires scalar or pointer parameters",
                .{name},
            )),
        }
    }
}

fn conventionIntegerWidth(bits: u16) bool {
    return bits == 1 or bits == 8 or bits == 16 or bits == 32 or bits == 64;
}

pub fn irConvention(convention: types.CallingConvention) ?c.ig_cc {
    return switch (convention) {
        .c => @intCast(c.IG_CC_C),
        .preserve_none => @intCast(c.IG_CC_PRESERVE_NONE),
        .preserve_most => @intCast(c.IG_CC_PRESERVE_MOST),
        .custom => null,
    };
}

pub fn customConventionName(ctx: *Context, node: u32, name: ?[]const u8) Error![:0]const u8 {
    const text = name orelse return ctx.fail(node, "internal error: custom calling convention without a name");
    return ctx.arena.dupeSentinel(u8, text, 0);
}

pub fn applyFunctionVisibility(
    ctx: *Context,
    node: u32,
    handle: *c.ig_func,
    visibility: ast.Visibility,
    local: bool,
) Error!void {
    if (visibility == .default or local) return;
    const value: c.ig_visibility = switch (visibility) {
        .default => unreachable,
        .hidden => c.IG_VISIBILITY_HIDDEN,
        .protected => c.IG_VISIBILITY_PROTECTED,
    };
    try ctx.succeed(node, c.ig_func_set_visibility(handle, value));
}

pub fn applyGlobalVisibility(
    ctx: *Context,
    node: u32,
    handle: *c.ig_global,
    visibility: ast.Visibility,
    local: bool,
) Error!void {
    if (visibility == .default or local) return;
    const value: c.ig_visibility = switch (visibility) {
        .default => unreachable,
        .hidden => c.IG_VISIBILITY_HIDDEN,
        .protected => c.IG_VISIBILITY_PROTECTED,
    };
    try ctx.succeed(node, c.ig_global_set_visibility(handle, value));
}
