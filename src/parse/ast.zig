const std = @import("std");

pub const ScopeKind = enum(u8) {
    undeclared,
    ordinary,
    type_name,
};

pub const Tag = enum(u8) {
    translation_unit,
    declaration,
    function_definition,
    static_assert,
    specifier,
    typedef_name,
    typeof,
    alignment,
    record,
    member,
    enumeration,
    enumerator,
    type_name,
    declarator,
    pointer,
    name,
    array,
    function,
    parameter,
    variadic,
    init_declarator,
    bit_width,
    initializer_list,
    designation,
    field_designator,
    index_designator,
    range_designator,
    compound,
    expression_statement,
    empty_statement,
    @"if",
    @"switch",
    @"while",
    do_while,
    @"for",
    for_omitted,
    goto,
    computed_goto,
    @"continue",
    @"break",
    @"return",
    case,
    case_range,
    default,
    label,
    assembly,
    // NOTE: an operand of `asm`, whose token is its constraint and whose child is the expression.
    asm_output,
    asm_input,
    identifier,
    number,
    character,
    string,
    unary,
    postfix,
    binary,
    assign,
    conditional,
    comma,
    call,
    index,
    member_access,
    cast,
    compound_literal,
    size_of,
    align_of,
    generic,
    generic_association,
    statement_expression,
    label_address,
    va_arg,
    offset_of,
    types_compatible,
};

pub const Node = struct {
    tag: Tag,
    // NOTE: the token that names or introduces the node.
    token: u32,
    // NOTE: how many nodes the subtree holds, this one included. A node follows all of its children.
    size: u32,
};

pub const Visibility = enum(u8) {
    default,
    hidden,
    protected,
};

// NOTE: the priority of a constructor or destructor that asks for none.
pub const default_priority: u16 = std.math.maxInt(u16);

// NOTE: what attributes and `asm` names say about a declaration or a struct.
pub const Note = struct {
    packed_layout: bool = false,
    may_alias: bool = false,
    alignment: u32 = 0,
    // NOTE: the bytes `__vector_size__` asks for.
    vector_size: u32 = 0,
    // NOTE: the width `__mode__` asks for.
    mode: u16 = 0,
    // NOTE: the token of the string that renames the symbol.
    symbol: ?u32 = null,
    unsupported: bool = false,
    // NOTE: a `target` attribute asked for AVX2, which changes how 256-bit vectors are passed.
    needs_avx2: bool = false,
    // NOTE: a `target` attribute asked for SSSE3 or SSE4.1.
    needs_ssse3: bool = false,
    needs_sse41: bool = false,
    weak: bool = false,
    common: bool = false,
    gnu_inline: bool = false,
    always_inline: bool = false,
    no_inline: bool = false,
    used: bool = false,
    visibility: ?Visibility = null,
    // NOTE: the priority a constructor or destructor runs at.
    constructor: ?u16 = null,
    destructor: ?u16 = null,
    // NOTE: the token of the string that names the section.
    section: ?u32 = null,
    // NOTE: the token of the string that names what this is another name for.
    alias: ?u32 = null,
    // NOTE: the token of the function `cleanup` names.
    cleanup: ?u32 = null,
    transparent: bool = false,
    bounds: u32 = 0,
    tail: bool = false,
    preserve_none: bool = false,
    preserve_most: bool = false,
    // NOTE: the token of the name in `[[ingot::callconv(name)]]`.
    convention: ?u32 = null,
    secret: bool = false,
    // NOTE: the token of the strategy name in `[[ingot::gc(name)]]`.
    gc: ?u32 = null,
    gc_ref: bool = false,

    pub fn merge(self: *Note, other: Note) void {
        self.packed_layout = self.packed_layout or other.packed_layout;
        self.may_alias = self.may_alias or other.may_alias;
        self.alignment = @max(self.alignment, other.alignment);
        if (other.vector_size != 0) self.vector_size = other.vector_size;
        if (other.mode != 0) self.mode = other.mode;
        if (other.symbol != null) self.symbol = other.symbol;
        self.unsupported = self.unsupported or other.unsupported;
        self.needs_avx2 = self.needs_avx2 or other.needs_avx2;
        self.needs_ssse3 = self.needs_ssse3 or other.needs_ssse3;
        self.needs_sse41 = self.needs_sse41 or other.needs_sse41;
        self.weak = self.weak or other.weak;
        self.common = self.common or other.common;
        self.gnu_inline = self.gnu_inline or other.gnu_inline;
        self.always_inline = self.always_inline or other.always_inline;
        self.no_inline = self.no_inline or other.no_inline;
        self.used = self.used or other.used;
        if (other.visibility != null) self.visibility = other.visibility;
        if (other.constructor != null) self.constructor = other.constructor;
        if (other.destructor != null) self.destructor = other.destructor;
        if (other.section != null) self.section = other.section;
        if (other.alias != null) self.alias = other.alias;
        if (other.cleanup != null) self.cleanup = other.cleanup;
        self.transparent = self.transparent or other.transparent;
        self.bounds = @max(self.bounds, other.bounds);
        self.tail = self.tail or other.tail;
        self.preserve_none = self.preserve_none or other.preserve_none;
        self.preserve_most = self.preserve_most or other.preserve_most;
        if (other.convention != null) self.convention = other.convention;
        self.secret = self.secret or other.secret;
        if (other.gc != null) self.gc = other.gc;
        self.gc_ref = self.gc_ref or other.gc_ref;
    }
};

pub const NodeRecipe = struct {
    tag: Tag,
    token: u32,
    size: u32,
};

pub const NoteRecipe = struct {
    node: u32,
    note: Note,
};

pub const BodyRecipe = struct {
    nodes: []const NodeRecipe = &.{},
    notes: []const NoteRecipe = &.{},
};

pub const LazyBody = struct {
    recipe: BodyRecipe,
    token_base: u32,
};

pub const MaterializedBody = struct {
    tree: Ast,
    body: u32,
};

pub const PrefixHash = struct {
    primary: u64,
    secondary: u64,
};

pub const Ast = struct {
    nodes: std.MultiArrayList(Node) = .empty,
    notes: std.AutoHashMapUnmanaged(u32, Note) = .empty,
    lazy_bodies: std.AutoHashMapUnmanaged(u32, LazyBody) = .empty,
    prefix_hashes: std.AutoHashMapUnmanaged(u32, PrefixHash) = .empty,

    // NOTE: yields the direct children of a node from the last to the first.
    pub const Children = struct {
        sizes: []const u32,
        first: usize,
        end: usize,

        pub fn next(self: *Children) ?u32 {
            if (self.end == self.first) return null;
            const child = self.end - 1;
            self.end -= self.sizes[child];
            return @intCast(child);
        }
    };

    pub fn children(self: *const Ast, index: u32) Children {
        const sizes = self.nodes.items(.size);
        return .{ .sizes = sizes, .first = index + 1 - sizes[index], .end = index };
    }

    pub fn root(self: *const Ast) u32 {
        return @intCast(self.nodes.len - 1);
    }

    pub fn materializeBody(
        self: *const Ast,
        arena: std.mem.Allocator,
        node: u32,
    ) !?MaterializedBody {
        const lazy = self.lazy_bodies.get(node) orelse return null;
        if (lazy.recipe.nodes.len == 0) return null;
        var tree = Ast{};
        try tree.nodes.ensureTotalCapacity(arena, lazy.recipe.nodes.len);
        for (lazy.recipe.nodes) |recipe| {
            try tree.nodes.append(arena, .{
                .tag = recipe.tag,
                .token = lazy.token_base + recipe.token,
                .size = recipe.size,
            });
        }
        for (lazy.recipe.notes) |recipe| {
            var note = recipe.note;
            if (note.symbol) |offset| note.symbol = lazy.token_base + offset;
            if (note.convention) |offset| note.convention = lazy.token_base + offset;
            if (note.gc) |offset| note.gc = lazy.token_base + offset;
            if (note.cleanup) |offset| note.cleanup = lazy.token_base + offset;
            if (note.section) |offset| note.section = lazy.token_base + offset;
            if (note.alias) |offset| note.alias = lazy.token_base + offset;
            try tree.notes.put(arena, recipe.node, note);
        }
        return .{ .tree = tree, .body = @intCast(lazy.recipe.nodes.len - 1) };
    }
};
