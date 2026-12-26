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

// NOTE: what attributes and `asm` names say about a declaration or a struct.
pub const Note = struct {
    packed_layout: bool = false,
    alignment: u32 = 0,
    // NOTE: the width `__mode__` asks for.
    mode: u16 = 0,
    // NOTE: the token of the string that renames the symbol.
    symbol: ?u32 = null,
    unsupported: bool = false,
    weak: bool = false,
    transparent: bool = false,

    pub fn merge(self: *Note, other: Note) void {
        self.packed_layout = self.packed_layout or other.packed_layout;
        self.alignment = @max(self.alignment, other.alignment);
        if (other.mode != 0) self.mode = other.mode;
        if (other.symbol != null) self.symbol = other.symbol;
        self.unsupported = self.unsupported or other.unsupported;
        self.weak = self.weak or other.weak;
        self.transparent = self.transparent or other.transparent;
    }
};

pub const Ast = struct {
    nodes: std.MultiArrayList(Node) = .empty,
    notes: std.AutoHashMapUnmanaged(u32, Note) = .empty,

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
};
