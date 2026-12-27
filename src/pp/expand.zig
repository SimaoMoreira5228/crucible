const std = @import("std");
const Token = @import("token.zig").Token;
const Macro = @import("macro.zig").Macro;
const Scanner = @import("../lex/scanner.zig").Scanner;
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Error = @import("preprocessor.zig").Error;

pub const Context = struct {
    tokens: []const Token,
    next: usize = 0,
    macro: ?*Macro = null,
    // NOTE: reading stops here instead of carrying on into what lies beneath.
    barrier: bool = false,
};

// NOTE: false when `token` is no macro invocation and belongs in the output as it is.
pub fn enter(pp: *Preprocessor, token: *Token) Error!bool {
    if (token.kind != .identifier or token.flags.no_expand) return false;
    const macro = (try pp.lookupMacro(token.id)) orelse return false;
    if (macro.disabled) {
        token.flags.no_expand = true;
        return false;
    }
    if (macro.builtin != .none) {
        try push(pp, try pp.builtinTokens(macro.builtin, token.*), null);
        return true;
    }

    // NOTE: with no expansion left to read, nothing refers to the lists the last one made.
    if (pp.contexts.items.len == 0) _ = pp.expansion.reset(.retain_capacity);

    var arguments: []const []const Token = &.{};
    if (macro.function_like) {
        const next = pp.peek() orelse return false;
        if (!next.is(.l_paren)) return false;
        _ = try pp.raw();
        const floor = pp.argument_floor;
        pp.argument_floor = pp.includes.items.len;
        defer pp.argument_floor = floor;
        arguments = try collectArguments(pp, macro, token.*);
    }
    const replaced = try substitute(pp, macro, arguments, token.*);
    try push(pp, replaced, macro);
    return true;
}

fn push(pp: *Preprocessor, tokens: []const Token, macro: ?*Macro) Error!void {
    if (macro) |active| active.disabled = true;
    try pp.contexts.append(pp.arena, .{ .tokens = tokens, .macro = macro });
}

pub fn expandList(pp: *Preprocessor, list: []const Token) Error![]const Token {
    const depth = pp.contexts.items.len;
    try pp.contexts.append(pp.arena, .{ .tokens = list, .barrier = true });
    var result: std.ArrayList(Token) = .empty;
    const scratch = pp.expansion.allocator();
    while (true) {
        var token = try pp.raw();
        if (token.kind == .end) break;
        if (try enter(pp, &token)) continue;
        try result.append(scratch, token);
    }
    std.debug.assert(pp.contexts.items.len == depth + 1);
    _ = pp.contexts.pop();
    return result.items;
}

fn collectArguments(pp: *Preprocessor, macro: *const Macro, name: Token) Error![]const []const Token {
    var arguments: std.ArrayList([]const Token) = .empty;
    var current: std.ArrayList(Token) = .empty;
    var depth: usize = 0;
    const scratch = pp.expansion.allocator();
    while (true) {
        var token = try pp.raw();
        if (token.kind == .end) return pp.fail(name.line, "unterminated macro invocation");
        if (token.is(.l_paren)) {
            depth += 1;
        } else if (token.is(.r_paren)) {
            if (depth == 0) break;
            depth -= 1;
        } else if (token.is(.comma) and depth == 0) {
            const rest = macro.variadic and arguments.items.len + 1 == macro.parameters.len;
            if (!rest) {
                try arguments.append(scratch, current.items);
                current = .empty;
                continue;
            }
        }
        if (token.flags.starts_line) token.flags.after_space = true;
        token.flags.starts_line = false;
        try current.append(scratch, token);
    }
    try arguments.append(scratch, current.items);

    if (macro.parameters.len == 0 and arguments.items.len == 1 and arguments.items[0].len == 0) return &.{};
    if (macro.variadic and arguments.items.len + 1 == macro.parameters.len) {
        try arguments.append(scratch, &.{});
    }
    if (arguments.items.len != macro.parameters.len) return pp.fail(name.line, "wrong number of macro arguments");
    return arguments.items;
}

const Substitution = struct {
    pp: *Preprocessor,
    macro: *const Macro,
    arguments: []const []const Token,
    expanded: []?[]const Token,
    result: std.ArrayList(Token) = .empty,
    // NOTE: the left side of a `##` that produced no tokens.
    empty_left: bool = false,

    fn append(self: *Substitution, tokens: []const Token, after_space: bool) Error!void {
        const start = self.result.items.len;
        try self.result.appendSlice(self.pp.expansion.allocator(), tokens);
        if (tokens.len > 0) self.result.items[start].flags.after_space = after_space;
    }

    fn expandedArgument(self: *Substitution, index: usize) Error![]const Token {
        if (self.expanded[index]) |tokens| return tokens;
        const tokens = try expandList(self.pp, self.arguments[index]);
        self.expanded[index] = tokens;
        return tokens;
    }

    fn isVariadic(self: *const Substitution, index: usize) bool {
        return self.macro.variadic and index + 1 == self.macro.parameters.len;
    }

    fn run(self: *Substitution, body: []const Token) Error!void {
        var at: usize = 0;
        while (at < body.len) {
            const token = body[at];
            const pasted_next = at + 1 < body.len and body[at + 1].is(.hash_hash);

            if (self.macro.function_like and token.is(.hash) and at + 1 < body.len) {
                if (self.macro.parameterIndex(body[at + 1])) |index| {
                    const text = try stringize(self.pp.arena, self.arguments[index]);
                    try self.append(&.{.{ .kind = .string, .text = text, .line = token.line }}, token.flags.after_space);
                    at += 2;
                    continue;
                }
            }
            if (token.is(.hash_hash) and at > 0 and at + 1 < body.len) {
                at = try self.paste(body, at + 1);
                continue;
            }
            if (self.macro.variadic and std.mem.eql(u8, token.text, "__VA_OPT__")) {
                at = try self.optional(body, at);
                continue;
            }
            if (self.macro.parameterIndex(token)) |index| {
                const tokens = if (pasted_next) self.arguments[index] else try self.expandedArgument(index);
                self.empty_left = pasted_next and tokens.len == 0;
                try self.append(tokens, token.flags.after_space);
            } else {
                self.empty_left = false;
                try self.result.append(self.pp.expansion.allocator(), token);
            }
            at += 1;
        }
    }

    // NOTE: `at` is the right side of a `##`. Returns where to carry on.
    fn paste(self: *Substitution, body: []const Token, at: usize) Error!usize {
        const right = body[at];
        const index = self.macro.parameterIndex(right);
        const tokens: []const Token = if (index) |found| self.arguments[found] else body[at..][0..1];

        // NOTE: GNU `, ## __VA_ARGS__` drops the comma when no variable arguments were given.
        const comma = self.result.items.len > 0 and self.result.items[self.result.items.len - 1].is(.comma);
        if (index != null and self.isVariadic(index.?) and comma and body[at - 2].is(.comma)) {
            if (tokens.len == 0) {
                _ = self.result.pop();
            } else {
                try self.append(try self.expandedArgument(index.?), right.flags.after_space);
            }
            return at + 1;
        }

        if (tokens.len == 0) return at + 1;
        if (self.empty_left or self.result.items.len == 0) {
            self.empty_left = false;
            try self.append(tokens, right.flags.after_space);
            return at + 1;
        }
        const left = &self.result.items[self.result.items.len - 1];
        if (try join(self.pp, left.*, tokens[0])) |joined| {
            left.* = joined;
            try self.result.appendSlice(self.pp.expansion.allocator(), tokens[1..]);
        } else {
            try self.result.appendSlice(self.pp.expansion.allocator(), tokens);
        }
        return at + 1;
    }

    // NOTE: C23 `__VA_OPT__(...)` stands for its contents when the variable arguments expand to something.
    fn optional(self: *Substitution, body: []const Token, at: usize) Error!usize {
        if (at + 1 >= body.len or !body[at + 1].is(.l_paren)) return self.pp.fail(body[at].line, "bad __VA_OPT__");
        var depth: usize = 1;
        var end = at + 2;
        while (end < body.len) : (end += 1) {
            if (body[end].is(.l_paren)) depth += 1;
            if (body[end].is(.r_paren)) depth -= 1;
            if (depth == 0) break;
        }
        if (end == body.len) return self.pp.fail(body[at].line, "unterminated __VA_OPT__");
        if ((try self.expandedArgument(self.macro.parameters.len - 1)).len > 0) try self.run(body[at + 2 .. end]);
        return end + 1;
    }
};

fn substitute(
    pp: *Preprocessor,
    macro: *const Macro,
    arguments: []const []const Token,
    name: Token,
) Error![]const Token {
    const expanded = try pp.expansion.allocator().alloc(?[]const Token, arguments.len);
    @memset(expanded, null);
    var substitution = Substitution{ .pp = pp, .macro = macro, .arguments = arguments, .expanded = expanded };
    try substitution.run(macro.body);

    const result = substitution.result.items;
    for (result) |*token| {
        token.line = name.line;
        token.file = name.file;
        token.flags.starts_line = false;
    }
    if (result.len > 0) result[0].flags.after_space = name.flags.after_space;
    return result;
}

fn join(pp: *Preprocessor, left: Token, right: Token) Error!?Token {
    const text = try std.mem.concat(pp.arena, u8, &.{ left.text, right.text });
    var scanner = Scanner{ .text = text };
    const found = scanner.next();
    if (found.len != text.len) return null;
    var token = Token{
        .kind = found.kind,
        .punctuator = found.punctuator,
        .flags = .{ .after_space = left.flags.after_space },
        .text = text,
        .line = left.line,
    };
    if (found.kind == .identifier) token.id = try pp.identifiers.intern(pp.gpa, text);
    return token;
}

fn stringize(arena: std.mem.Allocator, tokens: []const Token) Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.append(arena, '"');
    for (tokens, 0..) |token, index| {
        if (index > 0 and token.flags.after_space) try text.append(arena, ' ');
        const quoted = token.kind == .string or token.kind == .character;
        for (token.text) |byte| {
            if (quoted and (byte == '"' or byte == '\\')) try text.append(arena, '\\');
            try text.append(arena, byte);
        }
    }
    try text.append(arena, '"');
    return text.items;
}
