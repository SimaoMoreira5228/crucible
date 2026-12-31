const std = @import("std");
const aliasing = @import("aliasing.zig");
const c = @import("ingot");
const Token = @import("../pp/token.zig").Token;
const Identifiers = @import("../lex/identifiers.zig").Identifiers;
const Id = @import("../lex/identifiers.zig").Id;
const ast = @import("../parse/ast.zig");
const capsule = @import("../parse/capsule.zig");
const types = @import("../sema/types.zig");
const extended = @import("../sema/extended.zig");
const conventions = @import("callconv.zig");
const vector = @import("vector.zig");
const conventions_mod = @import("callconv.zig");
const gc_mod = @import("gc.zig");
const debug = @import("debug.zig");
const scope_exit = @import("scope_exit.zig");
const cancel_mod = @import("../cancel.zig");

pub const Error = error{ CompileFailed, OutOfMemory, Cancelled };

pub const trap_overflow: u16 = 1;
pub const trap_bounds: u16 = 2;
pub const trap_null: u16 = 3;
pub const trap_builtin: u16 = 4;

pub const Diagnostic = struct {
    line: u32 = 0,
    file: u16 = 0,
    message: []const u8 = "",
};

pub const Storage = union(enum) {
    // NOTE: a local whose address is never taken, kept in SSA form.
    variable: *c.ig_var,
    local: *c.ig_value,
    global: Global,
    // NOTE: the name the symbol has in the object.
    function: [:0]const u8,
    type_name,
    constant: i128,
};

pub const Global = struct {
    handle: *c.ig_global,
    name: [:0]const u8,
};

pub const Symbol = struct {
    type: types.Id,
    storage: Storage,
    written: debug.Ref = 0,
    gc_strategy: ?[]const u8 = null,
    // NOTE: null until a declaration names one, so that only definitions take the command line's.
    visibility: ?ast.Visibility = null,
    inlining: c.ig_inlining = c.IG_INLINING_AUTOMATIC,
    features: u32 = 0,
    internal: bool = false,
    used: bool = false,
    constructor: ?u16 = null,
    destructor: ?u16 = null,
    section: ?u32 = null,
};

const Shadowed = struct {
    id: Id,
    previous: union(enum) {
        symbol: ?Symbol,
        tag: ?types.Id,
    },
};

pub const Value = struct {
    type: types.Id,
    // NOTE: null only for an expression of type `void`.
    value: ?*c.ig_value = null,
    bound: ?u64 = null,
    // NOTE: where a vector that was read lives, which its lanes are reached through.
    object_address: ?*c.ig_value = null,
    object_qualifiers: u8 = 0,
    // NOTE: for an array member that has just become a pointer, the bytes from it that a subscript may reach.
    range: ?u32 = null,
    // NOTE: reached through a `union` or a `may_alias` struct, whose members may be read as one another.
    punned: bool = false,
};

pub const Place = struct {
    type: types.Id,
    bits: ?types.Bits = null,
    range: ?u32 = null,
    punned: bool = false,
    // NOTE: an access through a pointer or to a member, where the type says what it cannot alias.
    typed: bool = false,
    target: union(enum) {
        variable: *c.ig_var,
        address: *c.ig_value,
    },
};

pub const Loop = struct {
    // NOTE: how many scope exits are pending outside what `break` and `continue` leave.
    exit_depth: usize = 0,
    next_depth: usize = 0,
    exit: *c.ig_block,
    // NOTE: null inside a `switch` that is not itself inside a loop.
    next: ?*c.ig_block,
};

pub const Range = struct {
    low: i128,
    // NOTE: how far above `low` the last value is.
    span: u128,
    block: *c.ig_block,
};

pub const Switch = struct {
    ranges: std.ArrayList(Range) = .empty,
    selector: types.Id,
    values: std.ArrayList(u64) = .empty,
    blocks: std.ArrayList(*c.ig_block) = .empty,
    fallback: ?*c.ig_block = null,
    body_start: ?*c.ig_block = null,
    depth: usize = 0,
};

pub const Dispatch = struct {
    block: *c.ig_block,
    target: *c.ig_var,
};

pub const Alias = struct {
    target: []const u8,
    node: u32,
};

pub const Function = struct {
    builder: *c.ig_builder,
    emitted: ?*c.ig_func = null,
    name: []const u8,
    result: types.Id,
    features: u32 = 0,
    convention: types.CallingConvention = .c,
    convention_name: ?[]const u8 = null,
    gc_strategy: ?*const gc_mod.Strategy = null,
    gc_explicit: ?[]const u8 = null,
    uses_ref: bool = false,
    // NOTE: sealed only at the end, when every predecessor is known.
    blocks: std.ArrayList(*c.ig_block) = .empty,
    labels: std.AutoHashMapUnmanaged(Id, *c.ig_block) = .empty,
    // NOTE: the labels taken with `&&`, whose values are their positions here, counted from one.
    addressed_labels: std.ArrayList(Id) = .empty,
    current: ?*c.ig_block = null,
    // NOTE: holds every stack slot, so that each dominates its uses however control reaches them.
    entry: ?*c.ig_block = null,
    // NOTE: every `goto *` jumps here, so that the switch over labels is emitted once.
    dispatch: ?Dispatch = null,
    defined_labels: std.AutoHashMapUnmanaged(Id, LabelState) = .empty,
    pending_gotos: std.AutoHashMapUnmanaged(Id, std.ArrayList(PendingGoto)) = .empty,
    addressed: std.AutoHashMapUnmanaged(Id, void) = .empty,
    loop: ?Loop = null,
    // NOTE: one for each variable length array or cleanup variable in a scope that is still open.
    exits: std.ArrayList(scope_exit.Exit) = .empty,
    switching: ?*Switch = null,
    // NOTE: whether the current block already ends in a jump or return.
    terminated: bool = false,
    scope: usize = 0,
    body: u32 = 0,
    debug_scope: u32 = 0,
    prologue: bool = false,
};

pub const LabelState = struct {
    exits: []const scope_exit.Exit,
};

pub const PendingGoto = struct {
    block: *c.ig_block,
    exits: []const scope_exit.Exit,
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    body_scratch: *std.heap.ArenaAllocator,
    validation_cache: ?*capsule.Cache = null,
    check_overflow: bool = false,
    check_bounds: bool = false,
    check_null: bool = false,
    c89: bool = false,
    wrap_signed: bool = false,
    strict_aliasing: bool = true,
    alias_classes: aliasing.Classes = .{},
    avx2: bool = false,
    // NOTE: the `IG_FEATURE_*` bits the whole translation unit is compiled for.
    features: u32 = 0,
    target_changes: []const @import("../pp/target.zig").Change = &.{},
    // NOTE: functions whose `inline` definition, wherever it is, has to make a symbol.
    external_definitions: std.AutoHashMapUnmanaged(Id, void) = .empty,
    default_visibility: ast.Visibility = .default,
    cancel: ?cancel_mod.Cancellation = null,
    tail_call: bool = false,
    tree: *const ast.Ast,
    tokens: []const Token,
    // NOTE: set while lowering a parameter list, where a length only the running function knows is left out.
    parameter_list: bool = false,
    // NOTE: how many lengths parameter lists have left out.
    runtime_bounds: u32 = 0,
    // NOTE: the variables holding the lengths of variable length arrays.
    lengths: std.ArrayList(*c.ig_var) = .empty,
    // NOTE: what INGOT numbers each of the preprocessor's files, when debug information is wanted.
    debug_files: []const u32 = &.{},
    debug: ?*debug.State = null,
    memory_locals: bool = false,
    // NOTE: what was declared `weak`, with where, until a definition takes it off.
    weak: std.AutoArrayHashMapUnmanaged(Id, u32) = .empty,
    packing: []const @import("../pp/pack.zig").Change = &.{},
    visibility_changes: []const @import("../pp/linkage.zig").Change = &.{},
    // NOTE: the frontend-defined calling conventions declared by `#pragma ingot callconv`.
    conventions: []const conventions_mod.Definition = &.{},
    gc_strategies: []const gc_mod.Strategy = &.{},
    names: *const Identifiers,
    context: *c.ig_context,
    module: *c.ig_module,
    types: types.Table,
    symbols: std.AutoHashMapUnmanaged(Id, Symbol) = .empty,
    // NOTE: struct, union and enum tags have a namespace of their own.
    tags: std.AutoHashMapUnmanaged(Id, types.Id) = .empty,
    shadowed: std.ArrayList(Shadowed) = .empty,
    records: u32 = 0,
    complex_layouts: [2]?*const c.ig_struct = .{ null, null },
    function: ?*Function = null,
    strings: u32 = 0,
    special_globals: u32 = 0,
    va_list: types.Id = 0,
    // NOTE: where expressions outside any function are typed.
    scratch: ?*Function = null,
    // NOTE: functions whose address or call was emitted, which decides what static inline ones are needed.
    referenced: std.AutoHashMapUnmanaged(Id, void) = .empty,
    // NOTE: the file scope objects that have a definition.
    defined: std.AutoHashMapUnmanaged(Id, void) = .empty,
    // NOTE: the link names this translation unit defines, which are what an alias may name.
    definitions: std.StringHashMapUnmanaged(void) = .empty,
    aliases: std.StringArrayHashMapUnmanaged(Alias) = .empty,
    diagnostic: Diagnostic = .{},

    pub fn fail(self: *Context, node: u32, message: []const u8) Error {
        const index = self.tree.nodes.items(.token)[node];
        const found: Token = if (index < self.tokens.len) self.tokens[index] else .{ .kind = .end };
        self.diagnostic = .{ .line = found.line, .file = found.file, .message = message };
        return error.CompileFailed;
    }

    pub fn undeclared(self: *Context, node: u32) Error {
        const message = try std.fmt.allocPrint(self.arena, "{s} is not declared", .{self.token(node).text});
        return self.fail(node, message);
    }

    pub fn tag(self: *const Context, node: u32) ast.Tag {
        return self.tree.nodes.items(.tag)[node];
    }

    pub fn token(self: *const Context, node: u32) Token {
        return self.tokens[self.tree.nodes.items(.token)[node]];
    }

    pub fn checkCancelled(self: *Context) Error!void {
        if (self.cancel) |cancel| try cancel.check();
    }

    pub fn ensureGcStrategy(self: *Context, node: u32) Error!void {
        const function = self.function orelse return;
        if (function.gc_strategy != null) return;
        const name = function.gc_explicit orelse blk: {
            if (self.gc_strategies.len == 0) {
                return self.fail(node, "ingot::gc_ref requires a declared GC strategy");
            }
            if (self.gc_strategies.len > 1) {
                return self.fail(node, "ingot::gc_ref requires ingot::gc(name) when several GC strategies are declared");
            }
            break :blk self.gc_strategies[0].name;
        };
        const strategy = gc_mod.find(self.gc_strategies, name) orelse {
            return self.fail(node, try std.fmt.allocPrint(self.arena, "GC strategy {s} is not declared", .{name}));
        };
        function.gc_strategy = strategy;
        if (function.emitted) |emitted| {
            const owned = try self.arena.dupeSentinel(u8, strategy.name, 0);
            try self.succeed(node, c.ig_func_set_gc_strategy(emitted, owned.ptr));
        }
    }

    // NOTE: what `#pragma pack` asks for at the closing brace of the record `node`, as GCC applies it.
    pub fn packAlignment(self: *const Context, node: u32) u32 {
        if (self.packing.len == 0) return 0;
        var position: usize = self.tree.nodes.items(.token)[node];
        var depth: usize = 0;
        while (position < self.tokens.len) : (position += 1) {
            if (self.tokens[position].is(.l_brace)) depth += 1;
            if (!self.tokens[position].is(.r_brace)) continue;
            if (depth <= 1) break;
            depth -= 1;
        }
        var alignment: u32 = 0;
        for (self.packing) |change| {
            if (change.position > position) break;
            alignment = change.alignment;
        }
        return alignment;
    }

    pub fn pragmaTarget(self: *const Context, node: u32) u32 {
        const position = self.tree.nodes.items(.token)[node];
        var features: u32 = 0;
        for (self.target_changes) |change| {
            if (change.position > position) break;
            features = change.features;
        }
        return features;
    }

    pub fn pragmaVisibility(self: *const Context, node: u32) ?ast.Visibility {
        const position = self.tree.nodes.items(.token)[node];
        var visibility: ?ast.Visibility = null;
        for (self.visibility_changes) |change| {
            if (change.position > position) break;
            visibility = change.visibility;
        }
        return visibility;
    }

    // NOTE: what is built from here on is reported as coming from where `node` is written.
    pub fn locate(self: *const Context, node: u32) void {
        if (self.debug_files.len == 0) return;
        const function = self.function orelse return;
        const found = self.token(node);
        if (found.file >= self.debug_files.len) return;
        // NOTE: the file is one the module numbered, so this cannot fail.
        _ = c.ig_builder_set_loc(function.builder, self.debug_files[found.file], found.line, 0);
    }

    pub fn children(self: *Context, node: u32) Error![]const u32 {
        var count: usize = 0;
        var counting = self.tree.children(node);
        while (counting.next()) |_| count += 1;

        const result = try self.arena.alloc(u32, count);
        var each = self.tree.children(node);
        while (each.next()) |child| {
            count -= 1;
            result[count] = child;
        }
        return result;
    }

    pub fn declare(self: *Context, id: Id, symbol: Symbol) Error!void {
        try self.shadowed.append(self.arena, .{ .id = id, .previous = .{ .symbol = self.symbols.get(id) } });
        try self.symbols.put(self.arena, id, symbol);
    }

    pub fn declareTag(self: *Context, id: Id, kind: types.Id) Error!void {
        try self.shadowed.append(self.arena, .{ .id = id, .previous = .{ .tag = self.tags.get(id) } });
        try self.tags.put(self.arena, id, kind);
    }

    pub fn enterScope(self: *const Context) usize {
        return self.shadowed.items.len;
    }

    pub fn declaredSince(self: *const Context, mark: usize, id: Id) bool {
        for (self.shadowed.items[mark..]) |entry| {
            if (entry.id == id and entry.previous == .tag) return true;
        }
        return false;
    }

    pub fn leaveScope(self: *Context, mark: usize) Error!void {
        while (self.shadowed.items.len > mark) {
            const entry = self.shadowed.pop().?;
            switch (entry.previous) {
                .symbol => |symbol| if (symbol) |found| {
                    try self.symbols.put(self.arena, entry.id, found);
                } else {
                    _ = self.symbols.remove(entry.id);
                },
                .tag => |tag_type| if (tag_type) |found| {
                    try self.tags.put(self.arena, entry.id, found);
                } else {
                    _ = self.tags.remove(entry.id);
                },
            }
        }
    }

    // NOTE: a struct, union or complex value is carried as the address of an object holding it.
    pub fn isRecord(self: *const Context, id: types.Id) bool {
        const kind = self.types.get(id).kind;
        return kind == .record or kind == .complex;
    }

    pub fn note(self: *Context, node: u32) Error!ast.Note {
        const found = self.tree.notes.get(node) orelse return .{};
        if (found.unsupported) return self.fail(node, "this attribute is not supported yet");
        return found;
    }

    // NOTE: the name an `asm` label asks for, or the one in the source.
    pub fn linkName(self: *Context, id: Id, found: ast.Note) Error![:0]const u8 {
        const index = found.symbol orelse return self.arena.dupeSentinel(u8, self.names.name(id), 0);
        return self.joinedStrings(index);
    }

    // NOTE: the text of the string literals that start at token `first`.
    pub fn joinedStrings(self: *Context, first: u32) Error![:0]const u8 {
        var index = first;
        var name: std.ArrayList(u8) = .empty;
        while (index < self.tokens.len and self.tokens[index].kind == .string) : (index += 1) {
            const text = self.tokens[index].text;
            try name.appendSlice(self.arena, text[1 .. text.len - 1]);
        }
        return self.arena.dupeSentinel(u8, name.items, 0);
    }

    pub fn irType(self: *Context, node: u32, id: types.Id) Error!*c.ig_type {
        const value = self.types.get(id);
        const result = switch (value.kind) {
            .void => c.ig_type_void(self.context),
            .boolean, .integer => c.ig_type_int(self.context, value.bits),
            .floating => if (value.quad)
                return self.fail(node, "__float128 is not supported yet")
            else if (value.bits > 64) blk: {
                try self.requireExtended(node);
                break :blk c.ig_type_x87(self.context);
            } else c.ig_type_float(self.context, value.bits),
            .pointer => if (value.gc_ref) blk: {
                if (self.function) |function| {
                    function.uses_ref = true;
                    try self.ensureGcStrategy(node);
                }
                break :blk c.ig_type_ref(self.context);
            } else c.ig_type_ptr(self.context),
            .function, .array, .record => c.ig_type_ptr(self.context),
            .vector => return vector.irType(self, node, id),
            .complex => if (value.bits <= 128)
                c.ig_type_ptr(self.context)
            else
                return self.fail(node, "_Complex long double is not supported yet"),
        };
        return result orelse self.fail(node, "out of types");
    }

    pub fn isExtended(self: *const Context, id: types.Id) bool {
        const value = self.types.get(id);
        return value.kind == .floating and value.bits > 64 and !value.quad;
    }

    // NOTE: elsewhere `long double` is the quadruple format.
    pub fn requireExtended(self: *Context, node: u32) Error!void {
        if (conventions.hostTarget() != .x86_64) return self.fail(node, "long double is only supported on x86-64");
    }

    pub fn extendedConstant(self: *Context, node: u32, value: extended.Extended) Error!*c.ig_value {
        const b = self.function.?.builder;
        const bytes = value.bytes();
        const word = try self.check(node, c.ig_type_int(self.context, 80));
        const bits = try self.check(node, c.ig_const_int_bytes(b, word, &bytes, bytes.len));
        const ty = try self.check(node, c.ig_type_x87(self.context));
        return self.check(node, c.ig_bitcast(b, bits, ty));
    }

    pub fn floatingZero(self: *Context, node: u32, id: types.Id) Error!*c.ig_value {
        const ty = try self.irType(node, id);
        if (self.isExtended(id)) return self.extendedConstant(node, .zero);
        return self.check(node, c.ig_const_float(self.function.?.builder, ty, 0));
    }

    // NOTE: the builder returns null when it rejects an instruction, which is a bug in the lowering.
    pub fn check(self: *Context, node: u32, value: anytype) Error!@typeInfo(@TypeOf(value)).optional.child {
        return value orelse self.fail(node, "internal error: INGOT rejected an instruction");
    }

    pub fn succeed(self: *Context, node: u32, status: anytype) Error!void {
        if (status != c.IG_OK) return self.fail(node, "internal error: INGOT rejected an instruction");
    }
};
