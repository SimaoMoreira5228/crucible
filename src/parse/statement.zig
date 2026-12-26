const parser = @import("parser.zig");
const declaration = @import("declaration.zig");
const expression = @import("expression.zig");

const Parser = parser.Parser;
const Error = parser.Error;

pub fn compound(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    try p.expect(.l_brace, "expected {");
    const scope = p.enterScope();
    defer p.leaveScope(scope);
    while (!p.accept(.r_brace)) {
        try item(p);
    }
    try p.add(.compound, token, start);
}

fn item(p: *Parser) Error!void {
    if (p.at >= p.tokens.len) return p.fail("unterminated block");
    if (p.acceptKeyword(.__label__)) {
        // NOTE: GNU local labels need no scope of their own here.
        while (!p.accept(.semicolon)) : (p.at += 1) {
            if (p.at >= p.tokens.len) return p.fail("expected ;");
        }
        return;
    }
    const is_label = p.identifier(0) != null and p.peek(1).is(.colon);
    if (!is_label and declaration.startsType(p, 0)) {
        // NOTE: an attribute alone is a statement, as `__attribute__((fallthrough));`.
        const before = p.at;
        const before_notes = p.noted();
        try p.skipAttributes();
        const statement_keyword = if (p.keyword(0)) |keyword| switch (keyword) {
            .@"if",
            .@"switch",
            .@"while",
            .do,
            .@"for",
            .goto,
            .@"continue",
            .@"break",
            .@"return",
            .case,
            .default,
            .@"asm",
            => true,
            else => false,
        } else false;
        if (p.is(.semicolon) or p.is(.l_brace) or statement_keyword or !declaration.startsType(p, 0)) {
            p.at = before;
            p.pending.items.len = before_notes;
            return statement(p);
        }
        p.at = before;
        p.pending.items.len = before_notes;
        return declaration.declaration(p, false);
    }
    try statement(p);
}

fn parenthesized(p: *Parser) Error!void {
    try p.expect(.l_paren, "expected (");
    try expression.comma(p);
    try p.expect(.r_paren, "expected )");
}

pub fn statement(p: *Parser) Error!void {
    try p.deeper();
    defer p.depth -= 1;
    const notes = p.noted();
    try p.skipAttributes();
    defer p.pending.items.len = notes;
    const token = p.at;
    const start = p.mark();
    if (p.is(.l_brace)) return compound(p);
    if (p.accept(.semicolon)) return p.add(.empty_statement, token, start);
    if (p.identifier(0) != null and p.peek(1).is(.colon)) {
        p.at += 2;
        try labelled(p);
        return p.add(.label, token, start);
    }

    const keyword = p.keyword(0);
    if (keyword == null or keyword.? != .@"return") {
        for (p.pending.items[notes..]) |note| {
            if (note.tail) return p.fail("musttail applies only to return statements");
        }
    }
    if (keyword == null) return expressionStatement(p);
    switch (keyword.?) {
        .@"if" => {
            p.at += 1;
            try parenthesized(p);
            try statement(p);
            if (p.acceptKeyword(.@"else")) try statement(p);
            try p.add(.@"if", token, start);
        },
        .@"switch", .@"while" => {
            p.at += 1;
            try parenthesized(p);
            try statement(p);
            try p.add(if (keyword == .@"switch") .@"switch" else .@"while", token, start);
        },
        .do => {
            p.at += 1;
            try statement(p);
            if (!p.acceptKeyword(.@"while")) return p.fail("expected while");
            try parenthesized(p);
            try p.expect(.semicolon, "expected ;");
            try p.add(.do_while, token, start);
        },
        .@"for" => try forStatement(p),
        .goto => {
            p.at += 1;
            const computed = p.accept(.star);
            if (computed) {
                try expression.comma(p);
            } else {
                if (p.identifier(0) == null) return p.fail("expected a label");
                try p.leaf(.name);
            }
            try p.expect(.semicolon, "expected ;");
            try p.add(if (computed) .computed_goto else .goto, token, start);
        },
        .@"continue", .@"break" => {
            p.at += 1;
            try p.expect(.semicolon, "expected ;");
            try p.add(if (keyword == .@"continue") .@"continue" else .@"break", token, start);
        },
        .@"return" => {
            p.at += 1;
            if (!p.is(.semicolon)) try expression.comma(p);
            try p.expect(.semicolon, "expected ;");
            try p.add(.@"return", token, start);
            try p.annotate(notes, false);
        },
        .case => {
            p.at += 1;
            try expression.conditional(p);
            const range = p.accept(.ellipsis);
            if (range) try expression.conditional(p);
            try p.expect(.colon, "expected :");
            try labelled(p);
            try p.add(if (range) .case_range else .case, token, start);
        },
        .default => {
            p.at += 1;
            try p.expect(.colon, "expected :");
            try labelled(p);
            try p.add(.default, token, start);
        },
        .@"asm" => {
            p.at += 1;
            while (p.keyword(0)) |qualifier| {
                if (qualifier != .@"volatile" and qualifier != .@"inline" and qualifier != .goto) break;
                p.at += 1;
            }
            try assemblyBody(p);
            try p.expect(.semicolon, "expected ;");
            try p.add(.assembly, token, start);
        },
        else => try expressionStatement(p),
    }
}

// NOTE: C23 and GNU let a label end a block or precede a declaration.
fn labelled(p: *Parser) Error!void {
    try p.skipAttributes();
    if (p.is(.r_brace)) return;
    try item(p);
}

fn forStatement(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    p.at += 1;
    try p.expect(.l_paren, "expected (");
    const scope = p.enterScope();
    defer p.leaveScope(scope);

    if (declaration.startsType(p, 0)) {
        try declaration.declaration(p, false);
    } else {
        try clause(p, .semicolon);
    }
    try clause(p, .semicolon);
    try clause(p, .r_paren);
    try statement(p);
    try p.add(.@"for", token, start);
}

fn clause(p: *Parser, closing: @import("../lex/token.zig").Punctuator) Error!void {
    if (p.is(closing)) {
        try p.add(.for_omitted, p.at, p.mark());
    } else {
        try expression.comma(p);
    }
    try p.expect(closing, "malformed for");
}

fn expressionStatement(p: *Parser) Error!void {
    const token = p.at;
    const start = p.mark();
    try expression.comma(p);
    try p.expect(.semicolon, "expected ;");
    try p.add(.expression_statement, token, start);
}

// NOTE: the template, then outputs, inputs, clobbers and labels, each list after a colon.
fn assemblyBody(p: *Parser) Error!void {
    try p.expect(.l_paren, "expected (");
    var section: u8 = 0;
    while (!p.accept(.r_paren)) {
        if (p.accept(.colon)) {
            section += 1;
        } else if (p.accept(.colon_colon)) {
            section +|= 2;
        } else if ((section == 1 or section == 2) and !p.accept(.comma)) {
            if (p.accept(.l_bracket)) {
                p.at += 1;
                try p.expect(.r_bracket, "expected ]");
            }
            const constraint = p.at;
            const start = p.mark();
            p.at += 1;
            try p.expect(.l_paren, "expected (");
            try expression.comma(p);
            try p.expect(.r_paren, "expected )");
            try p.add(if (section == 1) .asm_output else .asm_input, constraint, start);
        } else if (section != 1 and section != 2) {
            if (p.peek(0).kind == .end) return p.fail("unterminated asm");
            p.at += 1;
        }
    }
}
