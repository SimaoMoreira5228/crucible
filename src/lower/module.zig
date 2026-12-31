const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const inline_asm = @import("inline_asm.zig");
const types = @import("../sema/types.zig");
const declarations = @import("declaration.zig");
const statement = @import("statement.zig");
const conversion = @import("convert.zig");
const control = @import("control.zig");
const global = @import("global.zig");
const constant = @import("constant.zig");
const record = @import("record.zig");
const constructors = @import("constructors.zig");
const symbol_alias = @import("symbol_alias.zig");
const vector = @import("vector.zig");
const debug = @import("debug.zig");
const expression = @import("expression.zig");
const ast = @import("../parse/ast.zig");
const target_features = @import("../pp/target.zig");
const capsule = @import("../parse/capsule.zig");
const Id = @import("../lex/identifiers.zig").Id;

const Context = context.Context;
const Error = context.Error;

pub fn translationUnit(ctx: *Context) Error!void {
    var deferred: std.ArrayList(u32) = .empty;
    for (try ctx.children(ctx.tree.root())) |node| {
        try ctx.checkCancelled();
        switch (ctx.tag(node)) {
            .function_definition => if (try isOptional(ctx, node)) {
                _ = try declare(ctx, node);
                try deferred.append(ctx.arena, node);
            } else try definition(ctx, node),
            .declaration => try fileDeclaration(ctx, node),
            .static_assert => try constant.staticAssert(ctx, node),
            else => return ctx.fail(node, "unsupported declaration"),
        }
    }

    // NOTE: a static or plain inline function is compiled only when something needs it.
    var progress = true;
    while (progress) {
        progress = false;
        for (deferred.items) |*node| {
            try ctx.checkCancelled();
            if (node.* == std.math.maxInt(u32)) continue;
            const id = try definedName(ctx, node.*);
            const aliased = if (ctx.symbols.get(id)) |symbol|
                symbol.storage == .function and symbol_alias.isTarget(ctx, symbol.storage.function)
            else
                false;
            const exported = try isPlainInline(ctx, node.*) and ctx.external_definitions.contains(id);
            if (!ctx.referenced.contains(id) and !aliased and !exported) continue;
            try definition(ctx, node.*);
            node.* = std.math.maxInt(u32);
            progress = true;
        }
    }

    for (ctx.weak.keys(), ctx.weak.values()) |id, node| {
        if (!ctx.referenced.contains(id)) continue;
        const symbol = ctx.symbols.get(id) orelse continue;
        if (symbol.storage != .function) continue;

        const name = symbol.storage.function;
        const byte = try ctx.irType(node, types.unsigned_char);
        const declaration = try ctx.check(node, c.ig_global_new(ctx.module, name.ptr, byte, 1));
        try ctx.succeed(node, c.ig_global_set_linkage(declaration, c.IG_LINKAGE_WEAK));
    }
    try debug.completeRecords(ctx, ctx.tree.root());
    try symbol_alias.verifyTargets(ctx);
}

pub fn hasDeferred(ctx: *Context) Error!bool {
    for (try ctx.children(ctx.tree.root())) |node| {
        if (ctx.tag(node) == .function_definition and try isOptional(ctx, node)) return true;
    }
    return false;
}

pub fn validateDeferred(ctx: *Context) Error!void {
    var pack: ?u64 = null;
    for (try ctx.children(ctx.tree.root())) |node| {
        try ctx.checkCancelled();
        switch (ctx.tag(node)) {
            .function_definition => if (try isInlineOnly(ctx, node)) {
                // NOTE: system headers define these for builtins that only matter where they are called.
                _ = try declare(ctx, node);
            } else if (try isOptional(ctx, node)) {
                try validateDefinition(ctx, node, &pack);
            } else {
                _ = try declare(ctx, node);
            },
            .declaration => try fileDeclaration(ctx, node),
            .static_assert => try constant.staticAssert(ctx, node),
            else => return ctx.fail(node, "unsupported declaration"),
        }
    }
}

fn validateDefinition(ctx: *Context, node: u32, pack: *?u64) Error!void {
    const key = validationKey(ctx, node, pack);
    if (key) |found| {
        if (ctx.validation_cache.?.isValidated(found)) {
            _ = try declare(ctx, node);
            return;
        }
    }
    try definition(ctx, node);
    if (key) |found| try ctx.validation_cache.?.markValidated(found);
}

fn validationKey(ctx: *Context, node: u32, pack: *?u64) ?capsule.ValidationKey {
    if (ctx.validation_cache == null) return null;
    const prefix = ctx.tree.prefix_hashes.get(node) orelse return null;
    if (pack.* == null) pack.* = packHash(ctx.packing);
    const flags: u8 = @intFromBool(ctx.check_overflow) |
        (@as(u8, @intFromBool(ctx.check_bounds)) << 1) |
        (@as(u8, @intFromBool(ctx.check_null)) << 2) |
        (@as(u8, @intFromBool(ctx.c89)) << 3);
    return .{ .prefix = prefix, .pack = pack.*.?, .flags = flags };
}

fn packHash(packing: []const @import("../pp/pack.zig").Change) u64 {
    var hasher = std.hash.Wyhash.init(0x6a09e667f3bcc909);
    for (packing) |change| {
        var buffer: [12]u8 = undefined;
        std.mem.writeInt(u64, buffer[0..8], change.position, .little);
        std.mem.writeInt(u32, buffer[8..12], change.alignment, .little);
        hasher.update(&buffer);
    }
    var snapshot = hasher;
    return snapshot.final();
}

const Specifiers = struct {
    static: bool = false,
    external: bool = false,
    inlined: bool = false,
};

fn specifiersOf(ctx: *Context, node: u32) Error!Specifiers {
    var found: Specifiers = .{};
    for (try ctx.children(node)) |part| {
        if (ctx.tag(part) != .specifier) continue;
        const text = ctx.token(part).text;
        if (std.mem.eql(u8, text, "static")) found.static = true;
        if (std.mem.eql(u8, text, "extern")) found.external = true;
        if (std.mem.indexOf(u8, text, "inline") != null) found.inlined = true;
    }
    return found;
}

// NOTE: `extern inline` under GNU rules, asked for by the attribute or the C89 dialect, never makes a symbol.
fn isInlineOnly(ctx: *Context, node: u32) Error!bool {
    // NOTE: read without the checks of `Context.note`, which belong where the function is lowered.
    const gnu_rules = ctx.c89 or if (ctx.tree.notes.get(node)) |note| note.gnu_inline else false;
    if (!gnu_rules) return false;
    const found = try specifiersOf(ctx, node);
    return found.external and found.inlined;
}

// NOTE: a call left in place binds to the external definition, unless the body has to be inlined, as an
// intrinsic's does, and there may be none.
fn inlineOnlyLinkage(ctx: *Context, node: u32) c.ig_linkage {
    const forced = if (ctx.tree.notes.get(node)) |note| note.always_inline else false;
    return if (forced) c.IG_LINKAGE_LOCAL else c.IG_LINKAGE_AVAILABLE;
}

// NOTE: since C99, `inline` without `extern` or `static` makes no symbol unless another declaration asks for one.
fn isPlainInline(ctx: *Context, node: u32) Error!bool {
    if (ctx.c89) return false;
    if (ctx.tree.notes.get(node)) |note| {
        if (note.gnu_inline) return false;
    }
    const found = try specifiersOf(ctx, node);
    return found.inlined and !found.static and !found.external;
}

fn isOptional(ctx: *Context, node: u32) Error!bool {
    if (try isInlineOnly(ctx, node)) return true;
    if (try isPlainInline(ctx, node)) return true;
    const found = try specifiersOf(ctx, node);
    return found.static and found.inlined;
}

fn definedName(ctx: *Context, node: u32) Error!Id {
    for (try ctx.children(node)) |part| {
        if (ctx.tag(part) != .declarator) continue;
        var current = part;
        while (ctx.tag(current) != .name) {
            current = for (try ctx.children(current)) |inner| {
                if (ctx.tag(inner) == .name or ctx.tag(inner) == .declarator) break inner;
            } else return ctx.fail(node, "a function without a name");
        }
        return ctx.token(current).id;
    }
    return ctx.fail(node, "a function without a name");
}

fn fileDeclaration(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const alone = parts.len > 0 and ctx.tag(parts[parts.len - 1]) != .init_declarator;
    const specified = try declarations.scopedSpecifiers(ctx, parts, 0, alone);
    const written = try specifiersOf(ctx, node);
    for (parts[specified.count..]) |item| {
        if (ctx.tag(item) != .init_declarator) return ctx.fail(item, "unsupported declaration");
        const note = try ctx.note(item);
        const inner = try ctx.children(item);
        var declared = try declarations.declarator(ctx, inner[0], specified.type, specified.written);
        const spelled = declared.type;
        declared.type = try declarations.attributed(ctx, item, declared.type);
        if (declared.type != spelled) declared.written = 0;
        const id = declared.name orelse return ctx.fail(item, "a declaration without a name");
        if (!specified.typedef and ctx.types.get(declared.type).kind != .function) {
            const wanted = @max(note.alignment, specified.alignment);
            declared.type = try declarations.overaligned(ctx, declared.type, wanted);
        }
        if (specified.typedef) {
            const named = try declarations.aliasAligned(ctx, declared.type, note.alignment);
            var alias: debug.Ref = 0;
            if (ctx.debug != null) {
                alias = try debug.typedef(ctx, item, id, try debug.resolve(ctx, item, declared.written, named));
            }
            try ctx.declare(id, .{ .type = named, .storage = .type_name, .written = alias });
        } else if (note.alias) |target| {
            if (inner.len > 1) return ctx.fail(item, "an alias cannot be initialized");
            if (ctx.types.get(declared.type).kind == .function) {
                try declarations.declareFunction(ctx, item, id, declared.type, note);
            } else {
                if (!specified.static and !specified.external) {
                    return ctx.fail(item, "a variable alias must be declared extern or static");
                }
                var declaration = specified;
                declaration.external = true;
                declaration.static = false;
                try global.declare(ctx, item, id, declared.type, declaration, null, declared.written);
            }
            try symbol_alias.declare(ctx, item, id, target, specified.static, note);
        } else if (ctx.types.get(declared.type).kind == .function) {
            try declarations.declareFunction(ctx, item, id, declared.type, note);
            if (!written.inlined or written.external) try ctx.external_definitions.put(ctx.arena, id, {});
        } else {
            const initial: ?u32 = if (inner.len > 1) inner[1] else null;
            try global.declare(ctx, item, id, declared.type, specified, initial, declared.written);
        }
    }
}

// NOTE: names whose address is taken anywhere in the function, which must live in memory.
fn findAddressed(ctx: *Context, node: u32, function: *context.Function) Error!void {
    const size = ctx.tree.nodes.items(.size)[node];
    var index = node + 1 - size;
    while (index <= node) : (index += 1) {
        if (ctx.tag(index) == .label_address) {
            const id = ctx.token(index - 1).id;
            if (std.mem.findScalar(Id, function.addressed_labels.items, id) == null) {
                try function.addressed_labels.append(ctx.arena, id);
            }
        }
        if (!try inline_asm.takesAddress(ctx, index)) continue;
        const operand = index - 1;
        if (ctx.tag(operand) == .identifier) try function.addressed.put(ctx.arena, ctx.token(operand).id, {});
    }
}

const Header = struct {
    declared: declarations.Declared,
    // NOTE: the types an old style definition gives its parameters, before promotion.
    written: []const types.Id,
    specified: declarations.Specified,
    id: Id,
};

fn declare(ctx: *Context, node: u32) Error!Header {
    const parts = try ctx.children(node);
    const specified = try declarations.specifiers(ctx, parts);
    const declared = try declarations.declarator(ctx, parts[specified.count], specified.type, specified.written);
    const id = declared.name orelse return ctx.fail(node, "a function without a name");
    const note = try ctx.note(node);
    var header_type = try declarations.applyConvention(ctx, node, declared.type, note);
    header_type = try declarations.applySecret(ctx, node, header_type, note);
    header_type = try declarations.applyGcRef(ctx, node, header_type, note);
    if (ctx.types.get(header_type).kind != .function) return ctx.fail(node, "not a function");
    var written: []const types.Id = &.{};
    if (ctx.types.get(header_type).unprototyped and declared.parameters.len > 0) {
        written = try oldStyleTypes(ctx, parts[specified.count + 1 .. parts.len - 1], declared.parameters);
        header_type = try promotedSignature(ctx, header_type, written);
    }
    // NOTE: no other object can call a `static` function by name, so its convention is only ours.
    if (note.features & target_features.avx2 == target_features.avx2 and !ctx.avx2 and !specified.static and passesWideVector(ctx, header_type)) {
        return ctx.fail(node, "a 256-bit vector in the signature of an AVX2 target function needs -mavx2");
    }
    try declarations.declareFunction(ctx, node, id, header_type, note);
    if (specified.static) ctx.symbols.getPtr(id).?.internal = true;
    return .{
        .declared = .{
            .type = header_type,
            .name = declared.name,
            .parameters = declared.parameters,
            .runtime_parameters = declared.runtime_parameters,
            .result_written = declared.result_written,
            .parameter_written = declared.parameter_written,
        },
        .written = written,
        .specified = specified,
        .id = id,
    };
}

// NOTE: the system compiler passes these in `ymm` registers, which only `-mavx2` for the whole file does here.
fn passesWideVector(ctx: *const Context, signature: types.Id) bool {
    const found = ctx.types.get(signature);
    for (found.parameters) |parameter| {
        if (record.isOneWideVector(ctx, parameter)) return true;
    }
    return record.isOneWideVector(ctx, found.child);
}

// NOTE: a parameter the declarations leave out is an `int`.
fn oldStyleTypes(ctx: *Context, parts: []const u32, names: []const ?Id) Error![]const types.Id {
    const result = try ctx.arena.alloc(types.Id, names.len);
    @memset(result, types.int_type);
    for (parts) |node| {
        const inner = try ctx.children(node);
        const specified = try declarations.specifiers(ctx, inner);
        for (inner[specified.count..]) |item| {
            const declarator = (try ctx.children(item))[0];
            const declared = try declarations.declarator(ctx, declarator, specified.type, specified.written);
            const found = ctx.types.get(declared.type);
            var kind = declared.type;
            if (found.kind == .array) kind = try ctx.types.pointer(ctx.arena, found.child);
            if (found.kind == .function) kind = try ctx.types.pointer(ctx.arena, kind);
            for (names, result) |name, *slot| {
                if (name == declared.name) slot.* = kind;
            }
        }
    }
    return result;
}

// NOTE: an old style function is passed its arguments after the default promotions.
fn promotedSignature(ctx: *Context, signature: types.Id, written: []const types.Id) Error!types.Id {
    var value = ctx.types.get(signature);
    const parameters = try ctx.arena.alloc(types.Id, written.len);
    for (written, parameters) |kind, *parameter| {
        parameter.* = if (kind == types.float_type) types.double_type else ctx.types.promote(kind);
    }
    value.parameters = parameters;
    return ctx.types.add(ctx.arena, value);
}

fn definition(ctx: *Context, node: u32) Error!void {
    try ctx.checkCancelled();
    const parts = try ctx.children(node);
    const header = try declare(ctx, node);
    const declared = header.declared;
    const specified = header.specified;
    const signature = ctx.types.get(declared.type);

    const parameters = try ctx.arena.alloc(?*c.ig_type, signature.parameters.len);
    for (signature.parameters, parameters) |kind, *parameter| {
        parameter.* = try ctx.irType(node, kind);
    }
    const declared_symbol = ctx.symbols.get(header.id).?;
    const name = declared_symbol.storage.function;
    try ctx.definitions.put(ctx.arena, name, {});
    const result = try ctx.irType(node, signature.child);
    const emitted = if (signature.convention == .custom)
        try ctx.check(node, c.ig_func_new_custom(
            ctx.module,
            name.ptr,
            (try declarations.customConventionName(ctx, node, signature.convention_name)).ptr,
            parameters.ptr,
            parameters.len,
            result,
        ))
    else
        try ctx.check(node, c.ig_func_new(
            ctx.module,
            name.ptr,
            declarations.irConvention(signature.convention) orelse
                return ctx.fail(node, "internal error: missing built-in calling convention"),
            parameters.ptr,
            parameters.len,
            result,
        ));
    const unexported = try isPlainInline(ctx, node) and !ctx.external_definitions.contains(header.id);
    const inline_only = try isInlineOnly(ctx, node);
    const local = specified.static or unexported;
    if (local) try ctx.succeed(node, c.ig_func_set_linkage(emitted, c.IG_LINKAGE_LOCAL));
    if (inline_only) try ctx.succeed(node, c.ig_func_set_linkage(emitted, inlineOnlyLinkage(ctx, node)));
    const visibility = declared_symbol.visibility orelse ctx.default_visibility;
    try declarations.applyFunctionVisibility(ctx, node, emitted, visibility, local);
    try ctx.succeed(node, c.ig_func_set_inlining(emitted, declared_symbol.inlining));
    try ctx.succeed(node, c.ig_func_set_features(emitted, declared_symbol.features));
    try ctx.succeed(node, c.ig_func_set_used(emitted, @intFromBool(declared_symbol.used)));
    if (declared_symbol.section) |token| {
        const section = try ctx.joinedStrings(token);
        if (c.ig_func_set_section(emitted, section.ptr) != c.IG_OK) {
            return ctx.fail(node, "a function cannot be placed in this section");
        }
    }
    const function_note = try ctx.note(node);
    if (function_note.tail) return ctx.fail(node, "musttail applies only to return statements");
    const declared_weak = ctx.weak.swapRemove(header.id);
    if (declared_weak or function_note.weak) try ctx.succeed(node, c.ig_func_set_linkage(emitted, c.IG_LINKAGE_WEAK));
    for (signature.parameters, 0..) |kind, index| {
        if (!ctx.isRecord(kind)) continue;
        const layout = try record.layout(ctx, node, kind);
        try ctx.succeed(node, c.ig_func_set_param_struct(emitted, @intCast(index), layout));
    }
    if (signature.variadic) try ctx.succeed(node, c.ig_func_set_variadic(emitted));
    if (ctx.isRecord(signature.child)) {
        try ctx.succeed(node, c.ig_func_set_result_struct(emitted, try record.layout(ctx, node, signature.child)));
    }

    var materialized: ?ast.MaterializedBody = null;
    const body_tree: ?*const ast.Ast = if (ctx.tree.lazy_bodies.contains(node)) blk: {
        _ = ctx.body_scratch.reset(.retain_capacity);
        materialized = try ctx.tree.materializeBody(ctx.body_scratch.allocator(), node) orelse
            return ctx.fail(node, "internal error: missing function body recipe");
        break :blk &materialized.?.tree;
    } else null;
    const body: u32 = if (materialized) |found| found.body else parts[parts.len - 1];

    var function = context.Function{
        .builder = try ctx.check(node, c.ig_builder_new(emitted)),
        .emitted = emitted,
        .name = ctx.names.name(header.id),
        .result = signature.child,
        .features = declared_symbol.features,
        .convention = signature.convention,
        .convention_name = signature.convention_name,
        .gc_explicit = declared_symbol.gc_strategy,
        .body = body,
    };
    if (ctx.debug != null) {
        if (debug.position(ctx, node)) |position| {
            try ctx.succeed(node, c.ig_func_set_debug(
                emitted,
                try debug.resolve(ctx, node, declared.result_written, signature.child),
                position.file,
                position.line,
                0,
                @intFromBool(signature.variadic),
                @intFromBool(!signature.unprototyped),
            ));
        }
    }
    // NOTE: a C object read before it is written holds an indeterminate value, which zero is.
    try ctx.succeed(node, c.ig_builder_set_uninitialized_policy(function.builder, c.IG_UNINITIALIZED_ZERO));
    ctx.function = &function;
    defer ctx.function = null;
    if (function.gc_explicit != null or signatureUsesGcRef(ctx, signature)) {
        try ctx.ensureGcStrategy(node);
    }
    ctx.locate(node);
    function.current = c.ig_builder_current(function.builder);
    function.entry = function.current;
    try findBodyAddressed(ctx, body_tree, body, &function);

    const scope = ctx.enterScope();
    function.scope = scope;
    // NOTE: parameter lengths are worked out in the body, which leaves the entry block open for stack slots.
    const start = try control.newBlock(ctx, node);
    var body_end = start;
    _ = try debug.setPrologue(ctx, node, true);
    for (signature.parameters, declared.parameters, 0..) |kind, parameter, index| {
        control.at(ctx, function.entry.?);
        const parameter_id = parameter orelse return ctx.fail(node, "a parameter without a name");
        const wanted = if (header.written.len > 0) header.written[index] else kind;
        var handle = try ctx.check(node, c.ig_builder_param_var(function.builder, @intCast(index)));
        var described = debug.Variable{
            .name = parameter_id,
            .type = wanted,
            .written = if (header.written.len == 0) declared.parameter_written[index] else 0,
            .parameter = @intCast(index + 1),
        };
        // NOTE: a struct arrives as the address of the callee's own copy.
        if (ctx.isRecord(kind)) {
            var address = try ctx.check(node, c.ig_builder_use(function.builder, handle));
            if (ctx.memory_locals and keptInMemory(ctx, kind)) {
                const size = ctx.types.size(kind).?;
                const copy = try control.allocate(ctx, node, size, ctx.types.alignment(kind));
                const source = try ctx.check(node, c.ig_builder_use(function.builder, handle));
                try expression.memory(ctx, node, "memcpy", copy, source, size);
                address = copy;
                described.address = copy;
            }
            try ctx.declare(parameter_id, .{ .type = kind, .storage = .{ .local = address } });
            try debug.variable(ctx, node, described);
            continue;
        }
        if (ctx.types.isSecret(kind)) {
            const raw = try ctx.check(node, c.ig_builder_use(function.builder, handle));
            try ctx.succeed(node, c.ig_mark_secret(function.builder, raw));
        }
        if (wanted != kind) {
            const passed = try ctx.check(node, c.ig_builder_use(function.builder, handle));
            const narrowed = try conversion.convert(ctx, node, .{ .type = kind, .value = passed }, wanted);
            handle = try ctx.check(node, c.ig_builder_var(function.builder, try ctx.irType(node, wanted)));
            try ctx.succeed(node, c.ig_builder_def(function.builder, handle, narrowed.value));
        }
        const stored = ctx.types.get(wanted);
        const needs_memory = stored.kind == .array or ctx.isRecord(wanted) or stored.kind == .vector or
            ctx.types.isVolatile(wanted) or ctx.types.isAtomic(wanted) or
            function.addressed.contains(parameter_id) or (ctx.memory_locals and keptInMemory(ctx, wanted));
        if (!needs_memory) {
            try ctx.declare(parameter_id, .{ .type = wanted, .storage = .{ .variable = handle } });
        } else {
            described.address = try spill(ctx, node, parameter_id, wanted, &handle);
        }
        try debug.variable(ctx, node, described);
        if (header.written.len > 0) continue;
        if (declared.runtime_parameters[index]) |part| {
            control.at(ctx, body_end);
            var symbol = ctx.symbols.get(parameter_id).?;
            symbol.type = (try declarations.parameter(ctx, part)).?.type;
            try ctx.declare(parameter_id, symbol);
            body_end = function.current.?;
        }
    }
    control.at(ctx, body_end);
    _ = try debug.setPrologue(ctx, node, false);
    try lowerBody(ctx, body_tree, body);
    try finish(ctx, node, start);
    if (declared_symbol.constructor) |priority| {
        try constructors.emit(ctx, node, name, .constructor, priority);
    }
    if (declared_symbol.destructor) |priority| {
        try constructors.emit(ctx, node, name, .destructor, priority);
    }
    try ctx.leaveScope(scope);
}

fn signatureUsesGcRef(ctx: *const Context, signature: types.Type) bool {
    if (ctx.types.hasGcRef(signature.child)) return true;
    for (signature.parameters) |parameter| {
        if (ctx.types.hasGcRef(parameter)) return true;
    }
    return false;
}

fn findBodyAddressed(
    ctx: *Context,
    tree: ?*const ast.Ast,
    body: u32,
    function: *context.Function,
) Error!void {
    const previous = ctx.tree;
    if (tree) |changed| ctx.tree = changed;
    defer ctx.tree = previous;
    try findAddressed(ctx, body, function);
}

fn lowerBody(ctx: *Context, tree: ?*const ast.Ast, body: u32) Error!void {
    const previous = ctx.tree;
    if (tree) |changed| ctx.tree = changed;
    defer ctx.tree = previous;
    try statement.statement(ctx, body);
}

// NOTE: a secret must not reach memory needlessly, and a collector finds its references in registers.
pub fn keptInMemory(ctx: *const Context, kind: types.Id) bool {
    return !ctx.types.isSecret(kind) and !ctx.types.hasGcRef(kind);
}

fn spill(ctx: *Context, node: u32, id: Id, kind: types.Id, handle: **c.ig_var) Error!*c.ig_value {
    const builder = ctx.function.?.builder;
    const byte = try ctx.irType(node, types.char_type);
    const long = try ctx.irType(node, types.long_type);
    const length = try ctx.check(node, c.ig_const_int(builder, long, @intCast(ctx.types.size(kind).?)));
    const address = try ctx.check(node, c.ig_alloca(builder, byte, length, ctx.types.alignment(kind)));
    const value = try ctx.check(node, c.ig_builder_use(builder, handle.*));
    const flags: u32 = if (ctx.types.isVolatile(kind)) c.IG_FLAG_VOLATILE else 0;
    _ = try ctx.check(node, c.ig_store(builder, address, value, 0, flags));
    try ctx.declare(id, .{ .type = kind, .storage = .{ .local = address } });
    return address;
}

fn finish(ctx: *Context, node: u32, start: *c.ig_block) Error!void {
    const function = ctx.function.?;
    if (!function.terminated) {
        // NOTE: falling off the end of `main` returns zero, elsewhere the value is left unspecified.
        var value: ?*c.ig_value = null;
        if (function.result != types.void_type) {
            const ty = try ctx.irType(node, function.result);
            value = if (vector.is(ctx, function.result))
                try vector.zero(ctx, node, function.result)
            else
                try ctx.check(node, if (ctx.types.isInteger(function.result))
                    c.ig_const_int(function.builder, ty, 0)
                else if (ctx.types.isFloating(function.result))
                    try ctx.floatingZero(node, function.result)
                else
                    c.ig_const_null(function.builder, ty));
        }
        try ctx.succeed(node, c.ig_builder_ret(function.builder, value));
    }
    try statement.finishDispatch(ctx, node);
    control.at(ctx, function.entry.?);
    _ = try debug.setPrologue(ctx, node, true);
    try control.jump(ctx, node, start);
    var labels = function.labels.keyIterator();
    while (labels.next()) |label| {
        if (!function.defined_labels.contains(label.*)) return ctx.fail(node, "undefined label");
    }
    for (function.blocks.items) |block| {
        try builderResult(ctx, node, c.ig_builder_seal(function.builder, block));
    }
    try builderResult(ctx, node, c.ig_builder_finish(function.builder));
}

fn builderResult(ctx: *Context, node: u32, status: c.ig_status) Error!void {
    if (status != c.IG_OK) return ctx.fail(node, "internal error: INGOT rejected an instruction");
}
