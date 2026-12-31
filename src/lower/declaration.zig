const std = @import("std");
const ast = @import("../parse/ast.zig");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const vector = @import("vector.zig");
const constant = @import("constant.zig");
const variable_array = @import("variable_array.zig");
const record = @import("record.zig");
const expression = @import("expression.zig");
const Id = @import("../lex/identifiers.zig").Id;
const attributes = @import("attributes.zig");
const debug = @import("debug.zig");

pub const applyConvention = attributes.applyConvention;
pub const applyFunctionVisibility = attributes.applyFunctionVisibility;
pub const applyGlobalVisibility = attributes.applyGlobalVisibility;
pub const applySecret = attributes.applySecret;
pub const applyGcRef = attributes.applyGcRef;
pub const validateConventionType = attributes.validateConventionType;
pub const irConvention = attributes.irConvention;
pub const customConventionName = attributes.customConventionName;
const gcName = attributes.gcName;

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
    // NOTE: what `_Alignas` asks of each object declared, which the declarators must not lose.
    alignment: u32 = 0,
    written: debug.Ref = 0,
};

pub const Declared = struct {
    type: types.Id,
    name: ?Id = null,
    // NOTE: the parameter names, when the declarator declares a function.
    parameters: []const ?Id = &.{},
    // NOTE: whether a parameter list was written, which `(void)` is, empty as it comes out.
    listed: bool = false,
    // NOTE: the declarations of the parameters with a length to work out on entry to the function.
    runtime_parameters: []const ?u32 = &.{},
    written: debug.Ref = 0,
    result_written: debug.Ref = 0,
    parameter_written: []const debug.Ref = &.{},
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
    complex: u8 = 0,

    fn resolve(self: Words) types.Id {
        const unsigned = self.unsigned > 0;
        if (self.void > 0) return types.void_type;
        if (self.complex > 0) {
            if (self.float > 0) return types.complex_float;
            return if (self.long > 0) types.complex_long_double else types.complex_double;
        }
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
    var automatic = false;
    var deduced = false;
    var written: debug.Ref = 0;
    for (parts) |node| {
        if (!isSpecifier(ctx, node)) break;
        result.count += 1;
        switch (ctx.tag(node)) {
            .typedef_name => {
                if (ctx.symbols.get(ctx.token(node).id)) |symbol| {
                    named = symbol.type;
                    written = symbol.written;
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
                const value: i128 = if (ctx.tag(operand) == .type_name)
                    ctx.types.alignment(try typeName(ctx, operand))
                else
                    @max((try constant.evaluate(ctx, operand)).value, 0);
                if (value > 4096 or (value != 0 and !std.math.isPowerOfTwo(@as(u128, @intCast(value))))) {
                    return ctx.fail(node, "invalid alignment");
                }
                result.alignment = @max(result.alignment, @as(u32, @intCast(value)));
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
                    words.complex += 1;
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
    if (qualified_atomic) {
        if (ctx.isExtended(result.type)) return ctx.fail(parts[0], "an atomic long double is not supported yet");
        result.type = try ctx.types.atomicOf(ctx.arena, result.type);
    }
    if (written != 0) {
        written = try debug.qualified(ctx, parts[0], written, qualifiers);
        if (qualified_atomic) written = try debug.atomic(ctx, parts[0], written);
        result.written = written;
    }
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
        .{ "_Float128", types.float128 },    .{ "__float128", types.float128 },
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

// NOTE: the type of an object asked to be aligned more than its type is, which `_Alignof` reports.
pub fn overaligned(ctx: *Context, kind: types.Id, alignment: u32) Error!types.Id {
    if (alignment <= ctx.types.alignment(kind)) return kind;
    return ctx.types.aligned(ctx.arena, kind, alignment);
}

// NOTE: unlike an object, an `aligned` typedef may also lower the alignment.
pub fn aliasAligned(ctx: *Context, kind: types.Id, alignment: u32) Error!types.Id {
    if (alignment == 0 or alignment == ctx.types.alignment(kind)) return kind;
    return ctx.types.aligned(ctx.arena, kind, alignment);
}

// NOTE: applies `__mode__`, the one attribute that changes which type a declarator names.
pub fn attributed(ctx: *Context, node: u32, kind: types.Id) Error!types.Id {
    const note = try ctx.note(node);
    if (note.bounds != 0) return ctx.fail(node, "ingot::bounds applies only to parameters");
    if (note.tail) return ctx.fail(node, "musttail applies only to return statements");
    if (note.gc != null and ctx.types.get(kind).kind != .function) {
        return ctx.fail(node, "ingot::gc applies only to functions");
    }
    var result = try applyConvention(ctx, node, kind, note);
    if (note.transparent) {
        const found = ctx.types.get(result);
        if (found.kind != .record or !found.record.?.is_union) return ctx.fail(node, "only a union can be transparent");
        found.record.?.transparent = true;
    }
    if (note.vector_size != 0 and !vector.is(ctx, result)) {
        result = try vector.declare(ctx, node, result, note.vector_size);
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
    if (note.may_alias) result = try ctx.types.mayAlias(ctx.arena, result);
    result = try applySecret(ctx, node, result, note);
    return applyGcRef(ctx, node, result, note);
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
    const previous = ctx.symbols.get(id);
    if (previous) |found| {
        if (note.symbol == null and found.storage == .function) name = found.storage.function;
    }
    const declared_gc = try gcName(ctx, node, note);
    const previous_gc = if (previous) |found| found.gc_strategy else null;
    if (declared_gc != null and previous_gc != null and
        !std.mem.eql(u8, declared_gc.?, previous_gc.?))
    {
        return ctx.fail(node, "conflicting GC strategies for a function declared before");
    }
    const inherited = if (previous) |found| found.visibility else null;
    const visibility = note.visibility orelse inherited orelse ctx.pragmaVisibility(node);
    const section = note.section orelse if (previous) |found| found.section else null;
    const constructor = note.constructor orelse if (previous) |found| found.constructor else null;
    const destructor = note.destructor orelse if (previous) |found| found.destructor else null;
    var inlining = if (previous) |found| found.inlining else c.IG_INLINING_AUTOMATIC;
    if (note.always_inline and inlining == c.IG_INLINING_AUTOMATIC) inlining = c.IG_INLINING_ALWAYS;
    if (note.no_inline) inlining = c.IG_INLINING_NEVER;
    var features: u32 = if (previous) |found| found.features else 0;
    if (note.needs_avx2) features |= c.IG_FEATURE_AVX2;
    if (note.needs_ssse3) features |= c.IG_FEATURE_SSSE3;
    if (note.needs_sse41) features |= c.IG_FEATURE_SSE41;
    try ctx.declare(id, .{
        .type = kind,
        .storage = .{ .function = name },
        .inlining = inlining,
        .features = features,
        .used = note.used or if (previous) |found| found.used else false,
        .gc_strategy = declared_gc orelse previous_gc,
        .visibility = visibility,
        .constructor = constructor,
        .destructor = destructor,
        .section = section,
    });
}

// NOTE: `signed` says how to read `value`, whose high bit may be that of an `unsigned __int128`.
fn fitsEnumValue(ctx: *Context, kind: types.Id, value: i128, signed: bool) bool {
    const found = ctx.types.get(kind);
    const negative = signed and value < 0;
    const bits: u16 = if (found.kind == .boolean) 1 else found.bits - @intFromBool(found.signed);
    if (negative) {
        if (!found.signed) return false;
        return bits >= 127 or value >= -(@as(i128, 1) << @intCast(bits));
    }
    return bits >= 128 or @as(u128, @bitCast(value)) >> @intCast(bits) == 0;
}

// NOTE: until the list is complete an enumerator has a type that holds it, as later ones may read it.
fn enumeratorType(ctx: *Context, value: i128) types.Id {
    const negative = value < 0;
    if (fitsEnumValue(ctx, types.int_type, value, negative)) return types.int_type;
    if (fitsEnumValue(ctx, types.unsigned_int, value, negative)) return types.unsigned_int;
    if (fitsEnumValue(ctx, types.long_type, value, negative)) return types.long_type;
    return types.unsigned_long;
}

fn packedEnumType(ctx: *Context, lowest: i128, highest: i128) types.Id {
    const candidates = if (lowest < 0)
        [_]types.Id{ types.signed_char, types.short_type, types.int_type, types.long_type }
    else
        [_]types.Id{ types.unsigned_char, types.unsigned_short, types.unsigned_int, types.unsigned_long };
    for (candidates) |kind| {
        if (fitsEnumValue(ctx, kind, lowest, true) and fitsEnumValue(ctx, kind, highest, false)) return kind;
    }
    return candidates[candidates.len - 1];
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

    var next: i128 = 0;
    var signed = true;
    var lowest: i128 = 0;
    var highest: i128 = 0;
    var listed = false;
    var enumerators: std.ArrayList(c.ig_debug_enumerator) = .empty;
    for (parts) |child| {
        if (ctx.tag(child) != .enumerator) continue;
        listed = true;
        const inner = try ctx.children(child);
        if (inner.len > 0) {
            const found = try constant.evaluate(ctx, inner[0]);
            next = found.value;
            signed = ctx.types.get(found.type).signed;
        }
        if (fixed) |kind| {
            if (!fitsEnumValue(ctx, kind, next, signed)) {
                return ctx.fail(child, "enumerator value is not representable in the underlying type");
            }
        } else if (!fitsEnumValue(ctx, types.long_type, next, signed) and
            !fitsEnumValue(ctx, types.unsigned_long, next, signed))
        {
            return ctx.fail(child, "enumerator value does not fit 64 bits");
        }
        const kind = fixed orelse enumeratorType(ctx, next);
        try ctx.declare(ctx.token(child).id, .{ .type = kind, .storage = .{ .constant = next } });
        lowest = @min(lowest, next);
        highest = @max(highest, next);
        if (ctx.debug != null) {
            const label = try ctx.arena.dupeSentinel(u8, ctx.names.name(ctx.token(child).id), 0);
            try enumerators.append(ctx.arena, .{ .name = label.ptr, .value = @truncate(next) });
        }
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
    const fits_int = fitsEnumValue(ctx, types.int_type, lowest, true) and
        fitsEnumValue(ctx, types.int_type, highest, false);
    const note = try ctx.note(node);
    const kind = if (note.packed_layout)
        packedEnumType(ctx, lowest, highest)
    else if (lowest < 0)
        (if (fits_int) types.int_type else types.long_type)
    else if (fitsEnumValue(ctx, types.unsigned_int, highest, false))
        types.unsigned_int
    else
        types.unsigned_long;
    if (lowest < 0 and !fitsEnumValue(ctx, kind, highest, false)) {
        return ctx.fail(node, "no integer type holds every enumerator value");
    }

    // NOTE: as gcc does, enumerators are `int` only if all of them fit, and have the enum's type if not.
    for (parts) |child| {
        if (ctx.tag(child) != .enumerator) continue;
        const symbol = ctx.symbols.getPtr(ctx.token(child).id).?;
        symbol.type = if (fits_int) types.int_type else kind;
    }
    const identity = if (tag) |id| blk: {
        const previous = ctx.tags.get(id) orelse break :blk null;
        break :blk ctx.types.get(previous).enum_identity;
    } else null;
    const enum_type = try ctx.types.enumeration(ctx.arena, kind, identity);
    if (tag) |id| try ctx.declareTag(id, enum_type);
    if (ctx.debug != null) try debug.enumeration(ctx, node, enum_type, tag, enumerators.items);
    return enum_type;
}

pub fn declarator(ctx: *Context, node: u32, base: types.Id, base_written: debug.Ref) Error!Declared {
    const parts = try ctx.children(node);
    var current = base;
    var written = base_written;
    var result_written: debug.Ref = 0;
    var parameter_written: []const debug.Ref = &.{};
    var at: usize = 0;
    while (at < parts.len and ctx.tag(parts[at]) == .pointer) : (at += 1) {
        current = try ctx.types.pointer(ctx.arena, current);
        var qualifiers: u8 = 0;
        for (try ctx.children(parts[at])) |child| qualifiers |= qualifier(ctx, child);
        current = try ctx.types.qualified(ctx.arena, current, qualifiers);
        if (written != 0) {
            written = try debug.qualified(ctx, node, try debug.pointer(ctx, node, written), qualifiers);
        }
    }

    var core: ?u32 = null;
    if (at < parts.len and (ctx.tag(parts[at]) == .name or ctx.tag(parts[at]) == .declarator)) {
        core = parts[at];
        at += 1;
    }

    var names: []const ?Id = &.{};
    var runtime: []const ?u32 = &.{};
    var listed = false;
    var suffix = parts.len;
    while (suffix > at) {
        suffix -= 1;
        const part = parts[suffix];
        if (ctx.tag(part) == .array) {
            current = try array(ctx, part, current);
            if (written != 0) {
                const made = ctx.types.get(current);
                written = try debug.array(ctx, node, written, if (made.length == null) made.count else null);
            }
        } else {
            const found = try parameters(ctx, part, current);
            result_written = written;
            parameter_written = found.parameter_written;
            current = found.type;
            if (written != 0) {
                written = try debug.function(ctx, node, written, ctx.types.get(current), parameter_written);
            }
            names = found.parameters;
            runtime = found.runtime_parameters;
            listed = true;
        }
    }

    var result = Declared{
        .type = current,
        .parameters = names,
        .listed = listed,
        .runtime_parameters = runtime,
        .written = written,
        .result_written = result_written,
        .parameter_written = parameter_written,
    };
    const found = core orelse return result;
    if (ctx.tag(found) == .name) {
        result.name = ctx.token(found).id;
        return result;
    }
    var inner = try declarator(ctx, found, current, written);
    if (!inner.listed) {
        inner.result_written = result_written;
        inner.parameter_written = parameter_written;
        inner.listed = listed;
        inner.parameters = names;
        inner.runtime_parameters = runtime;
    }
    return inner;
}

fn array(ctx: *Context, node: u32, element: types.Id) Error!types.Id {
    const variable = variable_array.isVariable(ctx, element);
    // NOTE: the elements of a parameter may still be waiting for their length.
    const pending = ctx.parameter_list and ctx.types.get(element).kind == .array;
    if (ctx.types.size(element) == null and !variable and !pending) {
        return ctx.fail(node, "array of an incomplete type");
    }
    var count: ?u64 = null;
    for (try ctx.children(node)) |child| {
        if (ctx.tag(child) == .specifier) continue;
        const size = constant.evaluate(ctx, child) catch |err| switch (err) {
            error.CompileFailed => {
                if (ctx.parameter_list) {
                    ctx.runtime_bounds += 1;
                    continue;
                }
                if (ctx.function == null) continue;
                return variable_array.declare(ctx, child, element, null);
            },
            else => return err,
        };
        if (ctx.types.get(size.type).signed and size.value < 0) return ctx.fail(node, "negative array size");
        count = std.math.cast(u64, @as(u128, @bitCast(size.value))) orelse return ctx.fail(node, "array is too large");
    }
    if (variable) {
        if (count) |length| return variable_array.declare(ctx, node, element, length);
    }
    return ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = count });
}

// NOTE: the type a parameter is passed as, or null for the `void` of an empty list.
pub fn parameter(ctx: *Context, node: u32) Error!?Declared {
    const inner = try ctx.children(node);
    const note = try ctx.note(node);
    const specified = try specifiers(ctx, inner);
    if (note.gc != null) return ctx.fail(node, "ingot::gc applies only to functions");
    const declared = try declarator(ctx, inner[specified.count], specified.type, specified.written);
    var kind = try applyConvention(ctx, node, declared.type, note);
    kind = try applySecret(ctx, node, kind, note);
    kind = try applyGcRef(ctx, node, kind, note);
    const found = ctx.types.get(kind);
    if (found.kind == .void and declared.name == null) return null;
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
    if (note.bounds != 0) {
        if (ctx.types.get(kind).kind != .pointer) {
            return ctx.fail(node, "ingot::bounds requires a pointer or array parameter");
        }
        kind = try ctx.types.withBounds(ctx.arena, kind, note.bounds);
    } else if (array_bound) |count| {
        kind = try ctx.types.withBounds(ctx.arena, kind, count);
    }
    return .{ .type = kind, .name = declared.name, .written = if (kind == declared.type) declared.written else 0 };
}

fn parameters(ctx: *Context, node: u32, result: types.Id) Error!Declared {
    var kinds: std.ArrayList(types.Id) = .empty;
    var names: std.ArrayList(?Id) = .empty;
    var runtime: std.ArrayList(?u32) = .empty;
    var written: std.ArrayList(debug.Ref) = .empty;
    var variadic = false;
    var old_style = false;
    const outer = ctx.parameter_list;
    ctx.parameter_list = true;
    defer ctx.parameter_list = outer;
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
            try runtime.append(ctx.arena, null);
            try written.append(ctx.arena, 0);
            old_style = true;
            continue;
        }

        const before = ctx.runtime_bounds;
        const declared = try parameter(ctx, part) orelse continue;
        try kinds.append(ctx.arena, declared.type);
        try names.append(ctx.arena, declared.name);
        try written.append(ctx.arena, declared.written);
        try runtime.append(ctx.arena, if (ctx.runtime_bounds != before) part else null);
    }
    const function = try ctx.types.add(ctx.arena, .{
        .kind = .function,
        .child = result,
        .parameters = kinds.items,
        .variadic = variadic,
        .unprototyped = parts.len == 0 or old_style,
    });
    return .{
        .type = function,
        .parameters = names.items,
        .runtime_parameters = runtime.items,
        .parameter_written = written.items,
    };
}

pub fn typeName(ctx: *Context, node: u32) Error!types.Id {
    const parts = try ctx.children(node);
    const note = try ctx.note(node);
    if (note.secret) return ctx.fail(node, "ingot::secret applies only to declarations and parameters");
    if (note.gc != null) return ctx.fail(node, "ingot::gc applies only to functions");
    const specified = try specifiers(ctx, parts);
    const kind = (try declarator(ctx, parts[specified.count], specified.type, 0)).type;
    return applyConvention(ctx, node, try applyGcRef(ctx, node, kind, note), note);
}
