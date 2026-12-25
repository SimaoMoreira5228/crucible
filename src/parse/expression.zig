const lex = @import("../lex/token.zig");
const parser = @import("parser.zig");
const declaration = @import("declaration.zig");
const statement = @import("statement.zig");

const Parser = parser.Parser;
const Error = parser.Error;
const Punctuator = lex.Punctuator;

pub fn comma(p: *Parser) Error!void {
    const start = p.mark();
    try assignment(p);
    while (p.is(.comma)) {
        const token = p.at;
        p.at += 1;
        try assignment(p);
        try p.add(.comma, token, start);
    }
}

pub fn assignment(p: *Parser) Error!void {
    try p.deeper();
    defer p.depth -= 1;
    const start = p.mark();
    try conditional(p);
    const found = p.peek(0);
    if (found.kind != .punctuator) return;
    switch (found.punctuator) {
        .equal, .star_equal, .slash_equal, .percent_equal, .plus_equal, .minus_equal => {},
        .less_less_equal, .greater_greater_equal, .amp_equal, .caret_equal, .pipe_equal => {},
        else => return,
    }
    const token = p.at;
    p.at += 1;
    try assignment(p);
    try p.add(.assign, token, start);
}

pub fn conditional(p: *Parser) Error!void {
    try p.deeper();
    defer p.depth -= 1;
    const start = p.mark();
    try binary(p, 1);
    if (!p.is(.question)) return;
    const token = p.at;
    p.at += 1;
    // NOTE: GNU lets the middle operand be left out.
    if (!p.is(.colon)) try comma(p);
    try p.expect(.colon, "expected : in a conditional");
    try conditional(p);
    try p.add(.conditional, token, start);
}

fn precedence(punctuator: Punctuator) u8 {
    return switch (punctuator) {
        .pipe_pipe => 1,
        .amp_amp => 2,
        .pipe => 3,
        .caret => 4,
        .amp => 5,
        .equal_equal, .bang_equal => 6,
        .less, .greater, .less_equal, .greater_equal => 7,
        .less_less, .greater_greater => 8,
        .plus, .minus => 9,
        .star, .slash, .percent => 10,
        else => 0,
    };
}

fn binary(p: *Parser, minimum: u8) Error!void {
    const start = p.mark();
    try cast(p);
    while (true) {
        const found = p.peek(0);
        if (found.kind != .punctuator) return;
        const level = precedence(found.punctuator);
        if (level < minimum) return;
        const token = p.at;
        p.at += 1;
        try binary(p, level + 1);
        try p.add(.binary, token, start);
    }
}

fn cast(p: *Parser) Error!void {
    while (p.acceptKeyword(.__extension__)) {}
    if (!p.is(.l_paren) or !declaration.startsType(p, 1)) return unary(p);
    try p.deeper();
    defer p.depth -= 1;
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try declaration.typeName(p);
    try p.expect(.r_paren, "expected )");
    if (p.is(.l_brace)) {
        try declaration.initializer(p);
        try p.add(.compound_literal, token, start);
        return suffixes(p, start);
    }
    try cast(p);
    try p.add(.cast, token, start);
}

fn unary(p: *Parser) Error!void {
    try p.deeper();
    defer p.depth -= 1;
    const token = p.at;
    const start = p.mark();
    const found = p.peek(0);
    if (found.kind == .punctuator) {
        switch (found.punctuator) {
            .plus_plus, .minus_minus => {
                p.at += 1;
                try unary(p);
                return p.add(.unary, token, start);
            },
            .amp, .star, .plus, .minus, .tilde, .bang => {
                p.at += 1;
                try cast(p);
                return p.add(.unary, token, start);
            },
            // NOTE: GNU takes the address of a label with `&&`.
            .amp_amp => {
                p.at += 1;
                if (p.identifier(0) == null) return p.fail("expected a label");
                try p.leaf(.name);
                return p.add(.label_address, token, start);
            },
            else => {},
        }
    }
    const keyword = p.keyword(0) orelse return postfix(p);
    switch (keyword) {
        .sizeof, ._Alignof => {
            p.at += 1;
            const tag: @import("ast.zig").Tag = if (keyword == .sizeof) .size_of else .align_of;
            if (p.is(.l_paren) and declaration.startsType(p, 1)) {
                p.at += 1;
                try declaration.typeName(p);
                try p.expect(.r_paren, "expected )");
                if (p.is(.l_brace)) {
                    try declaration.initializer(p);
                    try p.add(.compound_literal, token, start);
                    try suffixes(p, start);
                }
            } else {
                try unary(p);
            }
            try p.add(tag, token, start);
        },
        .__real__, .__imag__ => {
            p.at += 1;
            try cast(p);
            try p.add(.unary, token, start);
        },
        else => try postfix(p),
    }
}

fn postfix(p: *Parser) Error!void {
    const start = p.mark();
    try primary(p);
    try suffixes(p, start);
}

fn suffixes(p: *Parser, start: usize) Error!void {
    while (true) {
        const token = p.at;
        if (p.accept(.l_bracket)) {
            try comma(p);
            try p.expect(.r_bracket, "expected ]");
            try p.add(.index, token, start);
        } else if (p.accept(.l_paren)) {
            while (!p.accept(.r_paren)) {
                try assignment(p);
                if (!p.accept(.comma) and !p.is(.r_paren)) return p.fail("expected , or ) in a call");
            }
            try p.add(.call, token, start);
        } else if (p.accept(.period) or p.accept(.arrow)) {
            if (p.peek(0).kind != .identifier) return p.fail("expected a member name");
            try p.leaf(.name);
            try p.add(.member_access, token, start);
        } else if (p.accept(.plus_plus) or p.accept(.minus_minus)) {
            try p.add(.postfix, token, start);
        } else return;
    }
}

fn primary(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    const found = p.peek(0);
    switch (found.kind) {
        .number => return p.leaf(.number),
        .character => return p.leaf(.character),
        .string => {
            // NOTE: adjacent literals are one string, named by the first.
            while (p.peek(0).kind == .string) p.at += 1;
            return p.add(.string, token, start);
        },
        .identifier => {},
        else => {
            if (!p.accept(.l_paren)) return p.fail("expected an expression");
            if (p.is(.l_brace)) {
                try statement.compound(p);
                try p.expect(.r_paren, "expected )");
                return p.add(.statement_expression, token, start);
            }
            try comma(p);
            return p.expect(.r_paren, "expected )");
        },
    }
    const keyword = p.keyword(0) orelse return p.leaf(.identifier);
    switch (keyword) {
        ._Generic => try generic(p),
        .__builtin_va_arg, .__builtin_offsetof, .__builtin_types_compatible_p => try typeBuiltin(p, keyword),
        .true, .false, .nullptr => try p.leaf(.identifier),
        else => return p.fail("expected an expression"),
    }
}

fn generic(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try p.expect(.l_paren, "expected (");
    try assignment(p);
    while (p.accept(.comma)) {
        const first = p.at;
        const inner = p.mark();
        if (!p.acceptKeyword(.default)) try declaration.typeName(p);
        try p.expect(.colon, "expected :");
        try assignment(p);
        try p.add(.generic_association, first, inner);
    }
    try p.expect(.r_paren, "expected )");
    try p.add(.generic, token, start);
}

fn typeBuiltin(p: *Parser, keyword: @import("../lex/identifiers.zig").Keyword) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try p.expect(.l_paren, "expected (");
    if (keyword == .__builtin_va_arg) {
        try assignment(p);
        try p.expect(.comma, "expected ,");
        try declaration.typeName(p);
        try p.expect(.r_paren, "expected )");
        return p.add(.va_arg, token, start);
    }
    try declaration.typeName(p);
    try p.expect(.comma, "expected ,");
    if (keyword == .__builtin_types_compatible_p) {
        try declaration.typeName(p);
        try p.expect(.r_paren, "expected )");
        return p.add(.types_compatible, token, start);
    }
    try postfix(p);
    try p.expect(.r_paren, "expected )");
    try p.add(.offset_of, token, start);
}
