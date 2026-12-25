const std = @import("std");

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
    // NOTE: only those that change a layout are kept.
    layout_attribute,
};

pub const Node = struct {
    tag: Tag,
    // NOTE: the token that names or introduces the node.
    token: u32,
    // NOTE: how many nodes the subtree holds, this one included. A node follows all of its children.
    size: u32,
};

pub const Ast = struct {
    nodes: std.MultiArrayList(Node) = .empty,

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
