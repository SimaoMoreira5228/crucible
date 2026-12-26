const std = @import("std");
const ast = @import("../parse/ast.zig");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");
const variable_array = @import("variable_array.zig");
const record = @import("record.zig");
const expression = @import("expression.zig");
const Id = @import("../lex/identifiers.zig").Id;
const conventions_mod = @import("callconv.zig");

const Context = context.Context;
const Error = context.Error;

pub const Specified = struct {
    type: types.Id,
    typedef: bool = false,
    static: bool = false,
    external: bool = false,
    thread_local: bool = false,
    // NOTE: the type is that of the initializer.
    deduced: bool = false,
    // NOTE: `constexpr`, whose integers are constant expressions.
    constant: bool = false,
    // NOTE: how many leading children of the declaration were specifiers.
    count: usize,
};

pub const Declared = struct {
    type: types.Id,
    name: ?Id = null,
    // NOTE: the parameter names, when the declarator declares a function.
    parameters: []const ?Id = &.{},
};

const Words = struct {
    void: u8 = 0,
    float: u8 = 0,
    double: u8 = 0,
    boolean: u8 = 0,
    char: u8 = 0,
    short: u8 = 0,
    int: u8 = 0,
    int128: u8 = 0,
    long: u8 = 0,
    signed: u8 = 0,
    unsigned: u8 = 0,

    fn resolve(self: Words) types.Id {
        const unsigned = self.unsigned > 0;
        if (self.void > 0) return types.void_type;
        if (self.float > 0) return types.float_type;
        if (self.double > 0) return if (self.long > 0) types.long_double else types.double_type;
        if (self.boolean > 0) return types.bool_type;
        if (self.int128 > 0) return if (unsigned) types.unsigned_int128 else types.int128;
        if (self.char > 0) {
            if (unsigned) return types.unsigned_char;
            return if (self.signed > 0) types.signed_char else types.char_type;
        }
        if (self.short > 0) return if (unsigned) types.unsigned_short else types.short_type;
        if (self.long > 1) return if (unsigned) types.unsigned_long_long else types.long_long;
        if (self.long > 0) return if (unsigned) types.unsigned_long else types.long_type;
        return if (unsigned) types.unsigned_int else types.int_type;
    }
};

fn isSpecifier(ctx: *const Context, node: u32) bool {
    return switch (ctx.tag(node)) {
        .specifier, .typedef_name, .typeof, .alignment, .record, .enumeration => true,
        else => false,
    };
}

pub fn specifiers(ctx: *Context, parts: []const u32) Error!Specified {
    return scopedSpecifiers(ctx, parts, 0, false);
}

// NOTE: `alone` is set when no declarator follows, as in `struct s;`.
pub fn scopedSpecifiers(ctx: *Context, parts: []const u32, scope: usize, alone: bool) Error!Specified {
    var result = Specified{ .type = types.int_type, .count = 0 };
    var words = Words{};
    var named: ?types.Id = null;
    var qualified_atomic = false;
    var qualifiers: u8 = 0;
    var alignment: u32 = 0;
    var automatic = false;
    var deduced = false;
    for (parts) |node| {
        if (!isSpecifier(ctx, node)) break;
        result.count += 1;
        switch (ctx.tag(node)) {
            .typedef_name => {
                if (ctx.symbols.get(ctx.token(node).id)) |symbol| {
                    named = symbol.type;
                } else {
                    named = builtinType(ctx, ctx.token(node).text) orelse return ctx.fail(node, "unsupported built in type");
                }
            },
            .enumeration => named = try enumeration(ctx, node),
            .record => named = try record.specifier(ctx, node, scope, alone),
            .typeof => {
                const operand = (try ctx.children(node))[0];
                named = if (ctx.tag(operand) == .type_name) try typeName(ctx, operand) else try expression.typeOf(ctx, operand);
                if (std.mem.eql(u8, ctx.token(node).text, "_Atomic")) qualified_atomic = true;
            },
            .alignment => {
                const operand = (try ctx.children(node))[0];
                const value: u64 = if (ctx.tag(operand) == .type_name)
                    ctx.types.alignment(try typeName(ctx, operand))
                else
                    @intCast(@max((try constant.evaluate(ctx, operand)).value, 0));
                if (value > 4096 or (value != 0 and !std.math.isPowerOfTwo(value))) return ctx.fail(node, "invalid alignment");
                alignment = @max(alignment, @as(u32, @intCast(value)));
            },
            else => {
                qualifiers |= qualifier(ctx, node);
                const text = ctx.token(node).text;
                if (std.mem.eql(u8, text, "typedef")) {
                    result.typedef = true;
                } else if (std.mem.eql(u8, text, "static")) {
                    result.static = true;
                } else if (std.mem.eql(u8, text, "extern")) {
                    result.external = true;
                } else if (std.mem.eql(u8, text, "void")) {
                    words.void += 1;
                } else if (std.mem.eql(u8, text, "_Bool") or std.mem.eql(u8, text, "bool")) {
                    words.boolean += 1;
                } else if (std.mem.eql(u8, text, "char")) {
                    words.char += 1;
                } else if (std.mem.eql(u8, text, "short")) {
                    words.short += 1;
                } else if (std.mem.eql(u8, text, "int")) {
                    words.int += 1;
                } else if (std.mem.eql(u8, text, "long")) {
                    words.long += 1;
                } else if (std.mem.indexOf(u8, text, "unsigned") != null) {
                    words.unsigned += 1;
                } else if (std.mem.indexOf(u8, text, "signed") != null) {
                    words.signed += 1;
                } else if (std.mem.eql(u8, text, "float")) {
                    words.float += 1;
                } else if (std.mem.eql(u8, text, "double")) {
                    words.double += 1;
                } else if (std.mem.indexOf(u8, text, "omplex") != null) {
                    return ctx.fail(node, "complex numbers are not supported yet");
                } else if (std.mem.eql(u8, text, "__int128")) {
                    words.int128 += 1;
                } else if (std.mem.eql(u8, text, "_Thread_local") or std.mem.eql(u8, text, "__thread") or
                    std.mem.eql(u8, text, "thread_local"))
                {
                    result.thread_local = true;
                } else if (std.mem.eql(u8, text, "__auto_type")) {
                    deduced = true;
                } else if (std.mem.eql(u8, text, "auto")) {
                    automatic = true;
                } else if (std.mem.eql(u8, text, "_Atomic")) {
                    qualified_atomic = true;
                } else if (std.mem.eql(u8, text, "constexpr")) {
                    result.constant = true;
                } else if (std.mem.eql(u8, text, "_BitInt")) {
                    return ctx.fail(node, "bit-precise integers are not supported yet");
                }
            },
        }
    }
    // NOTE: C23 `auto` with nothing else to say what the type is takes it from the initializer.
    result.deduced = deduced or (automatic and named == null and std.meta.eql(words, Words{}));
    result.type = named orelse words.resolve();
    result.type = try ctx.types.qualified(ctx.arena, result.type, qualifiers);
    if (qualified_atomic) result.type = try ctx.types.atomicOf(ctx.arena, result.type);
    if (alignment > ctx.types.alignment(result.type)) result.type = try ctx.types.aligned(ctx.arena, result.type, alignment);
    return result;
}

fn qualifier(ctx: *const Context, node: u32) u8 {
    return switch (ctx.token(node).id.keyword() orelse return 0) {
        .@"const", .__const, .__const__ => types.const_qualifier,
        .@"volatile", .__volatile, .__volatile__ => types.volatile_qualifier,
        .restrict, .__restrict, .__restrict__ => types.restrict_qualifier,
        else => 0,
    };
}

fn builtinType(ctx: *const Context, name: []const u8) ?types.Id {
    const known = [_]struct { []const u8, types.Id }{
        .{ "_Float32", types.float_type },   .{ "_Float64", types.double_type },
        .{ "_Float32x", types.double_type }, .{ "_Float64x", types.long_double },
        .{ "_Float128", types.long_double }, .{ "__float128", types.long_double },
        .{ "__float80", types.long_double },
    };
    if (std.mem.eql(u8, name, "__builtin_va_list")) return ctx.va_list;
    if (std.mem.eql(u8, name, "__int128_t")) return types.int128;
    if (std.mem.eql(u8, name, "__uint128_t")) return types.unsigned_int128;
    for (known) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

// NOTE: applies `__mode__`, the one attribute that changes which type a declarator names.
pub fn attributed(ctx: *Context, node: u32, kind: types.Id) Error!types.Id {
    const note = try ctx.note(node);
    if (note.bounds != 0) return ctx.fail(node, "ingot::bounds applies only to parameters");
    if (note.tail) return ctx.fail(node, "musttail applies only to return statements");
    var result = try applyConvention(ctx, node, kind, note);
    if (note.transparent) {
        const found = ctx.types.get(result);
        if (found.kind != .record or !found.record.?.is_union) return ctx.fail(node, "only a union can be transparent");
        found.record.?.transparent = true;
    }
    if (note.mode != 0) {
        if (!ctx.types.isInteger(result)) return ctx.fail(node, "this mode is not supported yet");
        const signed = ctx.types.get(result).signed;
        result = switch (note.mode) {
            8 => if (signed) types.signed_char else types.unsigned_char,
            16 => if (signed) types.short_type else types.unsigned_short,
            32 => if (signed) types.int_type else types.unsigned_int,
            else => if (signed) types.long_type else types.unsigned_long,
        };
    }
    return applySecret(ctx, node, result, note);
}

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

// NOTE: only what no rule of compatibility could allow is reported: pointees are not compared.
fn clashes(ctx: *const Context, left: types.Id, right: types.Id) bool {
    const a = ctx.types.get(left);
    const b = ctx.types.get(right);
    if (a.kind != b.kind) return true;
    return switch (a.kind) {
        .integer, .floating => a.bits != b.bits or a.signed != b.signed,
        .record => a.record != b.record,
        else => false,
    };
}

fn checkRedeclaration(ctx: *Context, node: u32, id: Id, kind: types.Id) Error!void {
    const previous = ctx.symbols.get(id) orelse return;
    if (previous.storage != .function) return;
    const a = ctx.types.get(previous.type);
    const b = ctx.types.get(kind);
    if (b.kind != .function or a.kind != .function) return;
    if (!types.sameConvention(a, b)) {
        return ctx.fail(node, "conflicting calling conventions for a function declared before");
    }
    if (a.unprototyped or b.unprototyped) return;

    var conflicting = a.variadic != b.variadic or a.parameters.len != b.parameters.len or clashes(ctx, a.child, b.child);
    if (!conflicting) {
        for (a.parameters, b.parameters) |left, right| {
            conflicting = conflicting or clashes(ctx, left, right);
        }
    }
    if (conflicting) return ctx.fail(node, "conflicting types for a function declared before");
}

pub fn declareFunction(ctx: *Context, node: u32, id: Id, kind: types.Id, note: ast.Note) Error!void {
    try validateConventionType(ctx, node, kind);
    try checkRedeclaration(ctx, node, id, kind);
    if (note.weak) try ctx.weak.put(ctx.arena, id, node);
    var name = try ctx.linkName(id, note);
    if (ctx.symbols.get(id)) |previous| {
        if (note.symbol == null and previous.storage == .function) name = previous.storage.function;
    }
    try ctx.declare(id, .{ .type = kind, .storage = .{ .function = name } });
}

fn fitsEnumValue(ctx: *Context, kind: types.Id, value: i64) bool {
    const found = ctx.types.get(kind);
    if (found.kind == .boolean) return value == 0 or value == 1;
    if (!found.signed) {
        if (value < 0) return false;
        if (found.bits >= 64) return true;
        return @as(u64, @intCast(value)) <= (@as(u64, 1) << @intCast(found.bits)) - 1;
    }
    if (found.bits >= 64) return true;
    const limit = @as(i64, 1) << @intCast(found.bits - 1);
    return value >= -limit and value < limit;
}

// NOTE: the tag keeps gcc's choice of compatible type, which decides how an enum bit field reads.
fn enumeration(ctx: *Context, node: u32) Error!types.Id {
    var parts = try ctx.children(node);
    var tag: ?Id = null;
    if (parts.len > 0 and ctx.tag(parts[0]) == .name) {
        tag = ctx.token(parts[0]).id;
        parts = parts[1..];
    }
    var fixed: ?types.Id = null;
    for (parts) |child| {
        if (ctx.tag(child) != .type_name) continue;
        const kind = try typeName(ctx, child);
        if (!ctx.types.isInteger(kind)) return ctx.fail(child, "an enum underlying type must be an integer type");
        fixed = kind;
    }
    if (tag) |id| {
        if (ctx.tags.get(id)) |previous| {
            if (fixed) |kind| {
                if (!ctx.types.same(previous, kind)) return ctx.fail(node, "conflicting enum underlying type");
            }
        }
    }

    var next: i64 = 0;
    var negative = false;
    var listed = false;
    for (parts) |child| {
        if (ctx.tag(child) != .enumerator) continue;
        listed = true;
        const inner = try ctx.children(child);
        if (inner.len > 0) next = (try constant.evaluate(ctx, inner[0])).value;
        if (fixed) |kind| {
            if (!fitsEnumValue(ctx, kind, next)) return ctx.fail(child, "enumerator value is not representable in the underlying type");
        }
        try ctx.declare(ctx.token(child).id, .{ .type = fixed orelse types.int_type, .storage = .{ .constant = next } });
        negative = negative or next < 0;
        next +%= 1;
    }
    if (!listed) {
        if (tag) |id| {
            if (ctx.tags.get(id)) |kind| return kind;
            const kind = fixed orelse try ctx.types.enumeration(ctx.arena, types.int_type, null);
            try ctx.declareTag(id, kind);
            return kind;
        }
        return fixed orelse types.int_type;
    }
    if (fixed) |kind| {
        if (tag) |id| try ctx.declareTag(id, kind);
        return kind;
    }
    const kind = if (negative) types.int_type else types.unsigned_int;
    const identity = if (tag) |id| blk: {
        const previous = ctx.tags.get(id) orelse break :blk null;
        break :blk ctx.types.get(previous).enum_identity;
    } else null;
    const enum_type = try ctx.types.enumeration(ctx.arena, kind, identity);
    if (tag) |id| try ctx.declareTag(id, enum_type);
    return enum_type;
}

pub fn declarator(ctx: *Context, node: u32, base: types.Id) Error!Declared {
    const parts = try ctx.children(node);
    var current = base;
    var at: usize = 0;
    while (at < parts.len and ctx.tag(parts[at]) == .pointer) : (at += 1) {
        current = try ctx.types.pointer(ctx.arena, current);
        var qualifiers: u8 = 0;
        for (try ctx.children(parts[at])) |child| qualifiers |= qualifier(ctx, child);
        current = try ctx.types.qualified(ctx.arena, current, qualifiers);
    }

    var core: ?u32 = null;
    if (at < parts.len and (ctx.tag(parts[at]) == .name or ctx.tag(parts[at]) == .declarator)) {
        core = parts[at];
        at += 1;
    }

    var names: []const ?Id = &.{};
    var suffix = parts.len;
    while (suffix > at) {
        suffix -= 1;
        const part = parts[suffix];
        if (ctx.tag(part) == .array) {
            current = try array(ctx, part, current);
        } else {
            const found = try parameters(ctx, part, current);
            current = found.type;
            names = found.parameters;
        }
    }

    const found = core orelse return .{ .type = current, .parameters = names };
    if (ctx.tag(found) == .name) return .{ .type = current, .name = ctx.token(found).id, .parameters = names };
    var inner = try declarator(ctx, found, current);
    if (inner.parameters.len == 0) inner.parameters = names;
    return inner;
}

fn hasEffects(ctx: *const Context, node: u32) bool {
    switch (ctx.tag(node)) {
        .call, .assign, .postfix => return true,
        .unary => {
            const text = ctx.token(node).text;
            if (std.mem.eql(u8, text, "++") or std.mem.eql(u8, text, "--")) return true;
        },
        else => {},
    }
    var children = ctx.tree.children(node);
    while (children.next()) |child| {
        if (hasEffects(ctx, child)) return true;
    }
    return false;
}

fn array(ctx: *Context, node: u32, element: types.Id) Error!types.Id {
    const variable = variable_array.isVariable(ctx, element);
    if (ctx.types.size(element) == null and !variable) return ctx.fail(node, "array of an incomplete type");
    var count: ?u64 = null;
    for (try ctx.children(node)) |child| {
        if (ctx.tag(child) == .specifier) continue;
        const size = constant.evaluate(ctx, child) catch |err| switch (err) {
            error.CompileFailed => {
                // NOTE: a parameter's outermost length is dropped when it becomes a pointer.
                if (ctx.function == null and !hasEffects(ctx, child)) continue;
                if (ctx.function == null) return ctx.fail(child, "a parameter size with side effects is not supported");
                return variable_array.declare(ctx, child, element, null);
            },
            else => return err,
        };
        if (size.value < 0) return ctx.fail(node, "negative array size");
        count = @intCast(size.value);
    }
    if (variable) return variable_array.declare(ctx, node, element, count orelse return ctx.fail(node, "array of an incomplete type"));
    return ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = count });
}

fn parameters(ctx: *Context, node: u32, result: types.Id) Error!Declared {
    var kinds: std.ArrayList(types.Id) = .empty;
    var names: std.ArrayList(?Id) = .empty;
    var variadic = false;
    var old_style = false;
    const parts = try ctx.children(node);
    for (parts) |part| {
        if (ctx.tag(part) == .variadic) {
            variadic = true;
            continue;
        }
        // NOTE: an old style list names the parameters, whose types the definition declares afterwards.
        if (ctx.tag(part) == .name) {
            try kinds.append(ctx.arena, types.int_type);
            try names.append(ctx.arena, ctx.token(part).id);
            old_style = true;
            continue;
        }

        const inner = try ctx.children(part);
        const parameter_note = try ctx.note(part);
        const specified = try specifiers(ctx, inner);
        const declared = try declarator(ctx, inner[specified.count], specified.type);
        var kind = try applyConvention(ctx, part, declared.type, parameter_note);
        kind = try applySecret(ctx, part, kind, parameter_note);
        const found = ctx.types.get(kind);
        if (found.kind == .void and declared.name == null) continue;
        const array_bound: ?u64 = if (found.kind == .array) found.count else null;
        if (found.kind == .array) {
            var element = found.child;
            if (ctx.types.isSecret(kind)) element = try ctx.types.withSecret(ctx.arena, element);
            kind = try ctx.types.pointer(ctx.arena, element);
        }
        if (found.kind == .function) kind = try ctx.types.pointer(ctx.arena, kind);
        if (found.kind == .record and found.record.?.transparent and found.record.?.fields.len > 0) {
            kind = found.record.?.fields[0].type;
        }
        if (parameter_note.bounds != 0) {
            if (ctx.types.get(kind).kind != .pointer) {
                return ctx.fail(part, "ingot::bounds requires a pointer or array parameter");
            }
            kind = try ctx.types.withBounds(ctx.arena, kind, parameter_note.bounds);
        } else if (array_bound) |count| {
            kind = try ctx.types.withBounds(ctx.arena, kind, count);
        }
        try kinds.append(ctx.arena, kind);
        try names.append(ctx.arena, declared.name);
    }
    const function = try ctx.types.add(ctx.arena, .{
        .kind = .function,
        .child = result,
        .parameters = kinds.items,
        .variadic = variadic,
        .unprototyped = parts.len == 0 or old_style,
    });
    return .{ .type = function, .parameters = names.items };
}

pub fn typeName(ctx: *Context, node: u32) Error!types.Id {
    const parts = try ctx.children(node);
    const note = try ctx.note(node);
    if (note.secret) return ctx.fail(node, "ingot::secret applies only to declarations and parameters");
    const specified = try specifiers(ctx, parts);
    const kind = (try declarator(ctx, parts[specified.count], specified.type)).type;
    return applyConvention(ctx, node, kind, note);
}
