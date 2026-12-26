const std = @import("std");
const Token = @import("token.zig").Token;
const Macro = @import("macro.zig").Macro;
const Id = @import("../lex/identifiers.zig").Id;
const expand = @import("expand.zig");
const condition = @import("condition.zig");
const include_search = @import("include.zig");
const preprocessor = @import("preprocessor.zig");

const Preprocessor = preprocessor.Preprocessor;
const Include = preprocessor.Include;
const Error = preprocessor.Error;

const Name = enum {
    define,
    undef,
    include,
    include_next,
    embed,
    @"if",
    ifdef,
    ifndef,
    elif,
    elifdef,
    elifndef,
    @"else",
    endif,
    pragma,
    @"error",
    warning,
    line,
    ident,
};

fn current(pp: *Preprocessor) *Include {
    return &pp.includes.items[pp.includes.items.len - 1];
}

fn restOfLine(pp: *Preprocessor) []const Token {
    const include = current(pp);
    const tokens = include.file.tokens;
    const from = include.next;
    while (include.next < tokens.len and !tokens[include.next].flags.starts_line) include.next += 1;
    return tokens[from..include.next];
}

fn directiveMessage(pp: *Preprocessor, prefix: []const u8, tokens: []const Token) Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(pp.arena, prefix);
    for (tokens) |token| {
        try text.append(pp.arena, ' ');
        try text.appendSlice(pp.arena, token.text);
    }
    return text.toOwnedSlice(pp.arena);
}

// NOTE: the `#` has been consumed.
pub fn run(pp: *Preprocessor, line: u32) Error!void {
    const tokens = restOfLine(pp);
    if (tokens.len == 0) return;
    const name = std.meta.stringToEnum(Name, tokens[0].text) orelse {
        // NOTE: a line marker such as `# 33 "file"`.
        if (tokens[0].kind == .number) return;
        return pp.fail(line, "unknown directive");
    };
    const rest = tokens[1..];
    switch (name) {
        .define => try define(pp, rest, line),
        .undef => try pp.macros.put(pp.arena, try macroName(pp, rest, line), null),
        .include => try include_search.include(pp, rest, line, false),
        .include_next => try include_search.include(pp, rest, line, true),
        .embed => try include_search.embed(pp, rest, line),
        .ifdef => try open(pp, try namesMacro(pp, rest, line)),
        .ifndef => try open(pp, !try namesMacro(pp, rest, line)),
        .@"if" => try open(pp, try holds(pp, rest, line)),
        .elif, .elifdef, .elifndef, .@"else" => try alternative(pp, name, line),
        .endif => _ = current(pp).conditionals.pop() orelse return pp.fail(line, "#endif without #if"),
        .pragma => {
            if (rest.len > 0 and std.mem.eql(u8, rest[0].text, "once")) {
                current(pp).file.once = true;
            } else if (rest.len == 4 and std.mem.eql(u8, rest[0].text, "push_macro")) {
                try pushMacro(pp, rest[2]);
            } else if (rest.len == 4 and std.mem.eql(u8, rest[0].text, "pop_macro")) {
                try popMacro(pp, rest[2]);
            } else {
                try pp.addPragma(rest);
            }
        },
        .@"error" => return pp.fail(line, try directiveMessage(pp, "#error", rest)),
        .warning => try pp.warnings.append(pp.arena, .{
            .path = current(pp).name,
            .line = line,
            .message = try directiveMessage(pp, "#warning", rest),
        }),
        .line => try renumber(pp, rest, line),
        .ident => {},
    }
}

fn pragmaName(pp: *Preprocessor, token: Token) Error!Id {
    if (token.kind != .string or token.text.len < 3) return pp.fail(token.line, "expected a macro name in quotes");
    return pp.identifiers.intern(pp.gpa, token.text[1 .. token.text.len - 1]);
}

fn pushMacro(pp: *Preprocessor, token: Token) Error!void {
    const id = try pragmaName(pp, token);
    try pp.saved_macros.append(pp.arena, .{ .id = id, .macro = pp.macros.get(id) });
}

fn popMacro(pp: *Preprocessor, token: Token) Error!void {
    const id = try pragmaName(pp, token);
    var index = pp.saved_macros.items.len;
    while (index > 0) {
        index -= 1;
        if (pp.saved_macros.items[index].id != id) continue;
        try pp.macros.put(pp.arena, id, pp.saved_macros.orderedRemove(index).macro);
        return;
    }
}

fn renumber(pp: *Preprocessor, tokens: []const Token, line: u32) Error!void {
    const expanded = try expand.expandList(pp, tokens);
    if (expanded.len == 0) return pp.fail(line, "bad #line");
    const number = std.fmt.parseInt(u31, expanded[0].text, 10) catch return pp.fail(line, "bad #line");

    const include = current(pp);
    // NOTE: the number is that of the line after the directive.
    include.line_offset = @as(i64, number) - line - 1;
    if (expanded.len > 1 and expanded[1].kind == .string) {
        include.name = expanded[1].text[1 .. expanded[1].text.len - 1];
    }
}

fn macroName(pp: *Preprocessor, tokens: []const Token, line: u32) Error!Id {
    if (tokens.len == 0 or tokens[0].kind != .identifier) return pp.fail(line, "macro name missing");
    return tokens[0].id;
}

fn define(pp: *Preprocessor, tokens: []const Token, line: u32) Error!void {
    const name = try macroName(pp, tokens, line);
    const macro = try pp.arena.create(Macro);
    macro.* = .{};
    var at: usize = 1;

    if (tokens.len > 1 and tokens[1].is(.l_paren) and !tokens[1].flags.after_space) {
        macro.function_like = true;
        var parameters: std.ArrayList(Id) = .empty;
        at = 2;
        while (at < tokens.len and !tokens[at].is(.r_paren)) : (at += 1) {
            const token = tokens[at];
            if (token.is(.ellipsis)) {
                macro.variadic = true;
                // NOTE: GNU `name...` has named the parameter already.
                if (tokens[at - 1].kind != .identifier) {
                    try parameters.append(pp.arena, try pp.identifiers.intern(pp.gpa, "__VA_ARGS__"));
                }
            } else if (token.kind == .identifier) {
                try parameters.append(pp.arena, token.id);
            } else if (!token.is(.comma)) {
                return pp.fail(line, "bad macro parameter list");
            }
        }
        if (at == tokens.len) return pp.fail(line, "unterminated macro parameter list");
        at += 1;
        macro.parameters = parameters.items;
    }
    macro.body = tokens[at..];
    try pp.macros.put(pp.arena, name, macro);
}

// NOTE: replaces `defined` and the `__has_*` operators, which must see their operands unexpanded.
fn replaceOperators(pp: *Preprocessor, tokens: []const Token, line: u32) Error![]const Token {
    var result: std.ArrayList(Token) = .empty;
    var at: usize = 0;
    while (at < tokens.len) {
        const token = tokens[at];
        var answer: ?bool = null;
        if (std.mem.eql(u8, token.text, "defined")) {
            const parenthesized = at + 1 < tokens.len and tokens[at + 1].is(.l_paren);
            const operand = at + 1 + @as(usize, @intFromBool(parenthesized));
            if (operand >= tokens.len or tokens[operand].kind != .identifier) return pp.fail(line, "bad defined");
            answer = try namesMacro(pp, tokens[operand..], line);
            at = operand + 1 + @as(usize, @intFromBool(parenthesized));
        } else if (std.mem.startsWith(u8, token.text, "__has_") and at + 1 < tokens.len and tokens[at + 1].is(.l_paren)) {
            var depth: usize = 0;
            var end = at + 1;
            while (end < tokens.len) : (end += 1) {
                if (tokens[end].is(.l_paren)) depth += 1;
                if (tokens[end].is(.r_paren)) depth -= 1;
                if (depth == 0) break;
            }
            if (end == tokens.len) return pp.fail(line, "unterminated __has operator");
            answer = try has(pp, token.text, tokens[at + 2 .. end], line);
            at = end + 1;
        } else {
            try result.append(pp.arena, token);
            at += 1;
        }
        if (answer) |yes| {
            try result.append(pp.arena, .{ .kind = .number, .text = if (yes) "1" else "0", .line = line });
        }
    }
    return result.items;
}

// NOTE: the `__has_*` operators count as defined, which headers test before using them.
fn namesMacro(pp: *Preprocessor, tokens: []const Token, line: u32) Error!bool {
    const id = try macroName(pp, tokens, line);
    return pp.macros.get(id) != null or std.mem.startsWith(u8, tokens[0].text, "__has_");
}

fn has(pp: *Preprocessor, operator: []const u8, operand: []const Token, line: u32) Error!bool {
    if (std.mem.eql(u8, operator, "__has_include")) return include_search.exists(pp, operand, line, false);
    if (std.mem.eql(u8, operator, "__has_include_next")) return include_search.exists(pp, operand, line, true);

    const list = if (std.mem.eql(u8, operator, "__has_attribute"))
        pp.options.attributes
    else if (std.mem.eql(u8, operator, "__has_builtin"))
        pp.options.builtins
    else
        return false;
    if (operand.len == 0) return false;
    const wanted = std.mem.trim(u8, operand[0].text, "_");
    for (list) |name| {
        if (std.mem.eql(u8, std.mem.trim(u8, name, "_"), wanted)) return true;
    }
    return false;
}

fn holds(pp: *Preprocessor, tokens: []const Token, line: u32) Error!bool {
    const prepared = try replaceOperators(pp, tokens, line);
    const expanded = try expand.expandList(pp, prepared);
    // NOTE: expansion may have produced more operators.
    return condition.evaluate(pp, try replaceOperators(pp, expanded, line), line);
}

fn open(pp: *Preprocessor, taken: bool) Error!void {
    try current(pp).conditionals.append(pp.arena, .{ .taken = taken });
    if (!taken) try skip(pp);
}

// NOTE: reached at the end of a branch that was compiled, so every later one is skipped.
fn alternative(pp: *Preprocessor, name: Name, line: u32) Error!void {
    const stack = current(pp).conditionals.items;
    if (stack.len == 0) return pp.fail(line, "#else without #if");
    if (name == .@"else") stack[stack.len - 1].seen_else = true;
    try skip(pp);
}

fn skip(pp: *Preprocessor) Error!void {
    var depth: usize = 0;
    while (true) {
        const include = current(pp);
        const tokens = include.file.tokens;
        while (include.next < tokens.len and !tokens[include.next].isDirectiveStart()) include.next += 1;
        if (include.next >= tokens.len) return pp.fail(pp.line, "unterminated conditional");

        const line = tokens[include.next].line;
        include.next += 1;
        const rest = restOfLine(pp);
        if (rest.len == 0) continue;
        const name = std.meta.stringToEnum(Name, rest[0].text) orelse continue;
        switch (name) {
            .@"if", .ifdef, .ifndef => depth += 1,
            .endif => {
                if (depth > 0) {
                    depth -= 1;
                    continue;
                }
                _ = current(pp).conditionals.pop();
                return;
            },
            .@"else", .elif, .elifdef, .elifndef => {
                if (depth > 0) continue;
                const stack = current(pp).conditionals.items;
                const group = &stack[stack.len - 1];
                if (group.taken) continue;
                const taken = switch (name) {
                    .@"else" => true,
                    .elif => try holds(pp, rest[1..], line),
                    .elifdef => try namesMacro(pp, rest[1..], line),
                    else => !try namesMacro(pp, rest[1..], line),
                };
                if (!taken) continue;
                group.taken = true;
                return;
            },
            else => {},
        }
    }
}
