const std = @import("std");
const identifiers = @import("../lex/identifiers.zig");
const parser = @import("parser.zig");
const ast = @import("ast.zig");
const expression = @import("expression.zig");
const statement = @import("statement.zig");

const Parser = parser.Parser;
const Error = parser.Error;
const Id = identifiers.Id;

pub const Specifiers = struct {
    typedef: bool = false,
    // NOTE: a type has been named, so a following typedef name is being declared instead.
    typed: bool = false,
};

const Declarator = struct {
    name: ?Id = null,
    // NOTE: the parameter names of the function declarator applied to the name itself.
    parameters: []const Id = &.{},
    function: bool = false,
    // NOTE: nothing but the name, however many parentheses are around it.
    bare: bool = false,
};

pub fn startsType(p: *Parser, ahead: u32) bool {
    if (p.peek(ahead).is(.l_bracket) and p.peek(ahead + 1).is(.l_bracket)) return true;
    if (p.keyword(ahead)) |keyword| {
        return switch (keyword) {
            .auto, .char, .@"const", .double, .@"enum", .@"extern", .float, .@"inline", .int, .long => true,
            .register, .restrict, .short, .signed, .static, .@"struct", .typedef, .@"union", .unsigned => true,
            .void, .@"volatile", ._Alignas, ._Atomic, ._BitInt, ._Bool, ._Complex, ._Noreturn => true,
            ._Static_assert, ._Thread_local, .constexpr, .typeof, .typeof_unqual, .__int128 => true,
            .__attribute__, .__auto_type => true,
            .__extension__ => startsType(p, ahead + 1),
            else => false,
        };
    }
    const id = p.identifier(ahead) orelse return false;
    return p.scopeKind(id) == .type_name;
}

pub fn specifiers(p: *Parser) Error!Specifiers {
    var found = Specifiers{};
    while (true) {
        try p.skipAttributes();
        const keyword = p.keyword(0) orelse {
            const id = p.identifier(0) orelse return found;
            if (found.typed or p.scopeKind(id) != .type_name) return found;
            try p.leaf(.typedef_name);
            found.typed = true;
            continue;
        };
        switch (keyword) {
            .typedef => {
                found.typedef = true;
                try p.leaf(.specifier);
            },
            .void, .char, .short, .int, .long, .float, .double, .signed, .unsigned, ._Bool => {
                found.typed = true;
                try p.leaf(.specifier);
            },
            .__int128, .__auto_type => {
                found.typed = true;
                try p.leaf(.specifier);
            },
            .auto, .register, .static, .@"extern", .@"inline", ._Noreturn, ._Thread_local, .constexpr => {
                try p.leaf(.specifier);
            },
            .@"const", .@"volatile", .restrict, ._Complex => try p.leaf(.specifier),
            .@"struct", .@"union" => {
                try record(p);
                found.typed = true;
            },
            .@"enum" => {
                try enumeration(p);
                found.typed = true;
            },
            .typeof, .typeof_unqual => {
                try typeOperand(p, .typeof);
                found.typed = true;
            },
            ._Atomic => {
                if (!p.peek(1).is(.l_paren)) {
                    try p.leaf(.specifier);
                    continue;
                }
                try typeOperand(p, .typeof);
                found.typed = true;
            },
            ._BitInt => {
                const token = p.at;
                const start = p.mark();
                p.at += 1;
                try p.expect(.l_paren, "expected ( after _BitInt");
                try expression.conditional(p);
                try p.expect(.r_paren, "expected )");
                try p.add(.specifier, token, start);
                found.typed = true;
            },
            ._Alignas => try typeOperand(p, .alignment),
            else => return found,
        }
    }
}

fn typeOperand(p: *Parser, tag: ast.Tag) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try p.expect(.l_paren, "expected (");
    if (startsType(p, 0)) {
        try typeName(p);
    } else {
        try expression.comma(p);
    }
    try p.expect(.r_paren, "expected )");
    try p.add(tag, token, start);
}

fn record(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    const notes = p.noted();
    p.at += 1;
    try p.skipAttributes();
    const tagged = p.identifier(0) != null;
    if (tagged) try p.leaf(.name);
    if (!p.accept(.l_brace)) {
        if (!tagged) return p.fail("expected a tag or {");
        return p.add(.record, token, start);
    }
    try p.deeper();
    defer p.depth -= 1;
    while (!p.accept(.r_brace)) {
        if (p.accept(.semicolon)) continue;
        try member(p);
    }
    try p.skipAttributes();
    try p.add(.record, token, start);
    try p.annotate(notes, false);
}

fn member(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    if (p.keyword(0) == ._Static_assert) return staticAssert(p);
    const shared = p.noted();
    _ = try specifiers(p);
    const own = p.noted();
    while (!p.accept(.semicolon)) {
        const inner = p.mark();
        const first = p.at;
        if (!p.is(.colon)) _ = try declarator(p);
        if (p.accept(.colon)) {
            const width = p.mark();
            try expression.conditional(p);
            try p.add(.bit_width, first, width);
        }
        try p.skipAttributes();
        try p.add(.init_declarator, first, inner);
        try p.annotate(shared, true);
        p.pending.items.len = own;
        if (!p.accept(.comma) and !p.is(.semicolon)) return p.fail("expected ; after a member");
    }
    p.pending.items.len = shared;
    try p.add(.member, token, start);
}

fn enumeration(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    const notes = p.noted();
    p.at += 1;
    try p.skipAttributes();
    const tagged = p.identifier(0) != null;
    if (tagged) try p.leaf(.name);
    // NOTE: C23 fixes the underlying type after a colon.
    if (p.is(.colon) and startsType(p, 1)) {
        p.at += 1;
        try typeName(p);
    }
    if (!p.accept(.l_brace)) {
        if (!tagged) return p.fail("expected a tag or {");
        return p.add(.enumeration, token, start);
    }
    while (!p.accept(.r_brace)) {
        const name = p.identifier(0) orelse return p.fail("expected an enumerator");
        const inner = p.mark();
        const first = p.at;
        p.at += 1;
        try p.skipAttributes();
        if (p.accept(.equal)) try expression.conditional(p);
        try p.declareName(name, .ordinary);
        try p.add(.enumerator, first, inner);
        if (!p.accept(.comma) and !p.is(.r_brace)) return p.fail("expected , or }");
    }
    try p.skipAttributes();
    try p.add(.enumeration, token, start);
    // NOTE: kept, since `aligned` is applied to what is declared with the enum.
    try p.annotate(notes, true);
}

pub fn typeName(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    const notes = p.noted();
    _ = try specifiers(p);
    if (p.mark() == start) return p.fail("expected a type");
    const found = try declarator(p);
    if (found.name != null) return p.fail("a type name declares nothing");
    try p.add(.type_name, token, start);
    try p.annotate(notes, false);
}

fn nests(p: *Parser) bool {
    const next = p.peek(1);
    if (next.is(.r_paren) or next.is(.ellipsis)) return false;
    if (next.is(.star) or next.is(.l_paren) or next.is(.l_bracket) or next.is(.caret)) return true;
    if (p.keyword(1) == .__attribute__) return true;
    return p.identifier(1) != null and !startsType(p, 1);
}

// NOTE: named and abstract declarators alike. The node holds pointers, the core and suffixes in order.
fn declarator(p: *Parser) Error!Declarator {
    try p.deeper();
    defer p.depth -= 1;
    const token = p.at;
    const start = p.mark();
    var found = Declarator{};
    try p.skipAttributes();
    var pointed = false;
    while (p.is(.star) or p.is(.caret)) {
        pointed = true;
        const pointer = p.at;
        const qualifiers = p.mark();
        p.at += 1;
        while (true) {
            try p.skipAttributes();
            const keyword = p.keyword(0) orelse break;
            // NOTE: ignoring it here would give accesses that are not atomic.
            if (keyword == ._Atomic) return p.fail("_Atomic after * is not supported yet, use _Atomic(type)");
            if (keyword != .@"const" and keyword != .@"volatile" and keyword != .restrict) break;
            try p.leaf(.specifier);
        }
        try p.add(.pointer, pointer, qualifiers);
    }

    var direct = false;
    if (p.identifier(0)) |id| {
        found.name = id;
        direct = true;
        found.bare = !pointed;
        try p.leaf(.name);
    } else if (p.is(.l_paren) and nests(p)) {
        p.at += 1;
        found = try declarator(p);
        try p.expect(.r_paren, "expected ) in a declarator");
        // NOTE: `int (f)(void)` defines `f` as much as `int f(void)` does.
        direct = found.bare;
        found.bare = found.bare and !pointed;
    }

    while (true) {
        try p.skipAttributes();
        if (p.is(.l_bracket)) {
            try array(p);
        } else if (p.is(.l_paren)) {
            const names = try parameters(p);
            if (direct) {
                found.parameters = names;
                found.function = true;
            }
        } else break;
        direct = false;
        found.bare = false;
    }
    try p.add(.declarator, token, start);
    return found;
}

fn array(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    while (p.keyword(0)) |keyword| {
        if (keyword != .static and keyword != .@"const" and keyword != .restrict and keyword != .@"volatile") break;
        try p.leaf(.specifier);
    }
    if (p.is(.star) and p.peek(1).is(.r_bracket)) p.at += 1;
    if (!p.is(.r_bracket)) try expression.assignment(p);
    try p.expect(.r_bracket, "expected ]");
    try p.add(.array, token, start);
}

fn parameters(p: *Parser) Error![]const Id {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    const scope = p.enterScope();
    defer p.leaveScope(scope);
    var names: std.ArrayList(Id) = .empty;
    while (!p.accept(.r_paren)) {
        const first = p.at;
        const inner = p.mark();
        if (p.is(.ellipsis)) {
            try p.leaf(.variadic);
        } else if (p.identifier(0) != null and !startsType(p, 0)) {
            // NOTE: an old style identifier list.
            try names.append(p.arena, p.identifier(0).?);
            try p.leaf(.name);
        } else {
            const notes = p.noted();
            _ = try specifiers(p);
            if (p.mark() == inner) return p.fail("expected a parameter");
            const found = try declarator(p);
            if (found.name) |id| {
                try names.append(p.arena, id);
                try p.declareName(id, .ordinary);
            }
            try p.add(.parameter, first, inner);
            try p.annotate(notes, false);
        }
        if (!p.accept(.comma) and !p.is(.r_paren)) return p.fail("expected , or ) in parameters");
    }
    try p.add(.function, token, start);
    return names.items;
}

pub fn initializer(p: *Parser) Error!void {
    if (!p.is(.l_brace)) return expression.assignment(p);
    try p.deeper();
    defer p.depth -= 1;
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    while (!p.accept(.r_brace)) {
        try designated(p);
        if (!p.accept(.comma) and !p.is(.r_brace)) return p.fail("expected , or } in an initializer");
    }
    try p.add(.initializer_list, token, start);
}

fn designated(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    // NOTE: GNU also writes `field: value`.
    if (p.identifier(0) != null and p.peek(1).is(.colon)) {
        try p.leaf(.field_designator);
        p.at += 1;
        try initializer(p);
        return p.add(.designation, token, start);
    }
    var designators = false;
    while (p.is(.period) or p.is(.l_bracket)) : (designators = true) {
        if (p.accept(.period)) {
            if (p.identifier(0) == null) return p.fail("expected a member name");
            try p.leaf(.field_designator);
            continue;
        }
        const first = p.at;
        const inner = p.mark();
        p.at += 1;
        try expression.conditional(p);
        const range = p.accept(.ellipsis);
        if (range) try expression.conditional(p);
        try p.expect(.r_bracket, "expected ]");
        try p.add(if (range) .range_designator else .index_designator, first, inner);
    }
    if (designators) _ = p.accept(.equal);
    try initializer(p);
    if (designators) try p.add(.designation, token, start);
}

pub fn staticAssert(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try p.expect(.l_paren, "expected (");
    try expression.conditional(p);
    if (p.accept(.comma)) {
        if (p.peek(0).kind != .string) return p.fail("expected a string literal in a static assertion");
        const message_token = p.at;
        const message_start = p.mark();
        while (p.peek(0).kind == .string) p.at += 1;
        try p.add(.string, message_token, message_start);
    }
    try p.expect(.r_paren, "expected )");
    try p.expect(.semicolon, "expected ;");
    try p.add(.static_assert, token, start);
}

fn assemblyLabel(p: *Parser) Error!void {
    while (true) {
        try p.skipAttributes();
        if (!p.acceptKeyword(.@"asm")) return;
        if (p.peek(0).is(.l_paren) and p.peek(1).kind == .string) {
            try p.pending.append(p.arena, .{ .symbol = p.at + 1 });
        }
        try p.skipParentheses();
    }
}

pub fn declaration(p: *Parser, file_scope: bool) Error!void {
    const token = p.at;
    const start = p.mark();
    const shared = p.noted();
    try p.skipAttributes();
    if (p.keyword(0) == ._Static_assert) return staticAssert(p);
    const found = try specifiers(p);
    const own = p.noted();

    var first_declarator = true;
    while (!p.accept(.semicolon)) {
        const first = p.at;
        const inner = p.mark();
        const declared = try declarator(p);
        const name = declared.name orelse return p.fail("expected a name");
        try assemblyLabel(p);
        try p.declareName(name, if (found.typedef) .type_name else .ordinary);

        const body = file_scope and first_declarator and declared.function and !found.typedef and
            !p.is(.comma) and !p.is(.equal) and !p.is(.semicolon);
        if (body) return function(p, declared, token, start, shared);

        if (p.accept(.equal)) try initializer(p);
        try p.add(.init_declarator, first, inner);
        try p.annotate(shared, true);
        p.pending.items.len = own;
        first_declarator = false;
        if (!p.accept(.comma) and !p.is(.semicolon)) return p.fail("expected ; after a declaration");
    }
    p.pending.items.len = shared;
    try p.add(.declaration, token, start);
}

fn function(p: *Parser, declared: Declarator, token: u32, start: usize, notes: usize) Error!void {
    const attributes = try p.arena.dupe(ast.Note, p.pending.items[notes..]);
    p.pending.items.len = notes;
    const scope = p.enterScope();
    defer p.leaveScope(scope);
    for (declared.parameters) |id| {
        try p.declareName(id, .ordinary);
    }
    // NOTE: old style parameter declarations come between the declarator and the body.
    while (!p.is(.l_brace)) {
        if (!startsType(p, 0)) return p.fail("expected a function body");
        try declaration(p, false);
    }
    try statement.compound(p);
    try p.add(.function_definition, token, start);
    try p.pending.appendSlice(p.arena, attributes);
    try p.annotate(notes, false);
}

pub fn external(p: *Parser) Error!void {
    if (p.accept(.semicolon)) return;
    if (p.keyword(0) == .@"asm") {
        const token = p.at;
        p.at += 1;
        try p.skipParentheses();
        try p.expect(.semicolon, "expected ;");
        return p.add(.assembly, token, p.mark());
    }
    try declaration(p, true);
}
