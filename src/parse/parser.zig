const std = @import("std");
const Token = @import("../pp/token.zig").Token;
const lex = @import("../lex/token.zig");
const identifiers = @import("../lex/identifiers.zig");
const ast = @import("ast.zig");
const declaration = @import("declaration.zig");

const Keyword = identifiers.Keyword;
const Identifiers = identifiers.Identifiers;
const Id = identifiers.Id;

pub const Error = error{ ParseFailed, OutOfMemory };

// NOTE: keeps hostile input from overflowing the stack.
const max_depth = 2048;

// NOTE: type names GCC has built in, which headers use as if declared.
const builtin_types = [_][]const u8{
    "__builtin_va_list", "__int128_t", "__uint128_t", "__float128", "__float80", "__ibm128",
    "_Float16",          "_Float32",   "_Float64",    "_Float128",  "_Float32x", "_Float64x",
    "_Decimal32",        "_Decimal64", "_Decimal128", "__bf16",     "__fp16",
};

pub const Kind = enum(u8) {
    undeclared,
    ordinary,
    type_name,
};

const Shadowed = struct {
    id: Id,
    kind: Kind,
};

// NOTE: which names are typedefs, indexed by identifier, with what each scope hid so it can be put back.
pub const Scopes = struct {
    kinds: std.ArrayList(Kind) = .empty,
    shadowed: std.ArrayList(Shadowed) = .empty,

    pub fn get(self: *const Scopes, id: Id) Kind {
        const index = @backingInt(id);
        return if (index < self.kinds.items.len) self.kinds.items[index] else .undeclared;
    }

    pub fn declare(self: *Scopes, arena: std.mem.Allocator, id: Id, kind: Kind) !void {
        const index = @backingInt(id);
        if (index >= self.kinds.items.len) {
            try self.kinds.appendNTimes(arena, .undeclared, index + 1 - self.kinds.items.len);
        }
        try self.shadowed.append(arena, .{ .id = id, .kind = self.kinds.items[index] });
        self.kinds.items[index] = kind;
    }

    pub fn enter(self: *const Scopes) usize {
        return self.shadowed.items.len;
    }

    pub fn leave(self: *Scopes, mark: usize) void {
        while (self.shadowed.items.len > mark) {
            const entry = self.shadowed.pop().?;
            self.kinds.items[@backingInt(entry.id)] = entry.kind;
        }
    }
};

pub const Diagnostic = struct {
    line: u32 = 0,
    message: []const u8 = "",
    near: []const u8 = "",
};

pub const Parser = struct {
    // NOTE: holds the tree and the scopes, and is freed only as a whole.
    arena: std.mem.Allocator,
    tokens: []const Token,
    at: u32 = 0,
    tree: ast.Ast = .{},
    scopes: Scopes = .{},
    depth: u32 = 0,
    diagnostic: Diagnostic = .{},

    // NOTE: `tokens` are preprocessed, and `names` is the table their identifiers were interned in.
    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        names: *Identifiers,
        tokens: []const Token,
    ) Error!Parser {
        var self = Parser{ .arena = arena, .tokens = tokens };
        for (builtin_types) |name| {
            try self.scopes.declare(arena, try names.intern(gpa, name), .type_name);
        }
        return self;
    }

    pub fn parse(self: *Parser) Error!ast.Ast {
        try self.tree.nodes.ensureTotalCapacity(self.arena, self.tokens.len);
        while (self.at < self.tokens.len) {
            try declaration.external(self);
        }
        try self.add(.translation_unit, 0, 0);
        return self.tree;
    }

    pub fn mark(self: *const Parser) usize {
        return self.tree.nodes.len;
    }

    // NOTE: the nodes added since `start` become the children of this one.
    pub fn add(self: *Parser, tag: ast.Tag, token: u32, start: usize) Error!void {
        const size: u32 = @intCast(self.tree.nodes.len - start + 1);
        try self.tree.nodes.append(self.arena, .{ .tag = tag, .token = token, .size = size });
    }

    pub fn leaf(self: *Parser, tag: ast.Tag) Error!void {
        try self.add(tag, self.at, self.mark());
        self.at += 1;
    }

    pub fn peek(self: *const Parser, ahead: u32) Token {
        const index = self.at + ahead;
        return if (index < self.tokens.len) self.tokens[index] else .{ .kind = .end };
    }

    pub fn is(self: *const Parser, punctuator: lex.Punctuator) bool {
        return self.peek(0).is(punctuator);
    }

    pub fn accept(self: *Parser, punctuator: lex.Punctuator) bool {
        if (!self.is(punctuator)) return false;
        self.at += 1;
        return true;
    }

    pub fn expect(self: *Parser, punctuator: lex.Punctuator, message: []const u8) Error!void {
        if (!self.accept(punctuator)) return self.fail(message);
    }

    pub fn keyword(self: *const Parser, ahead: u32) ?Keyword {
        const token = self.peek(ahead);
        if (token.kind != .identifier) return null;
        const found = token.id.keyword() orelse return null;
        return switch (found) {
            .__alignof, .__alignof__, .alignof => ._Alignof,
            .__asm, .__asm__ => .@"asm",
            .__attribute => .__attribute__,
            .__const, .__const__ => .@"const",
            .__inline, .__inline__ => .@"inline",
            .__restrict, .__restrict__ => .restrict,
            .__signed, .__signed__ => .signed,
            .__thread, .thread_local => ._Thread_local,
            .__typeof, .__typeof__ => .typeof,
            .__volatile, .__volatile__ => .@"volatile",
            .__complex__ => ._Complex,
            .bool => ._Bool,
            .alignas => ._Alignas,
            .static_assert => ._Static_assert,
            else => found,
        };
    }

    pub fn acceptKeyword(self: *Parser, wanted: Keyword) bool {
        if (self.keyword(0) != wanted) return false;
        self.at += 1;
        return true;
    }

    pub fn identifier(self: *const Parser, ahead: u32) ?Id {
        const token = self.peek(ahead);
        if (token.kind != .identifier or token.id.keyword() != null) return null;
        return token.id;
    }

    pub fn deeper(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) return self.fail("nested too deeply");
    }

    // NOTE: passes over a parenthesized run of tokens whose contents nothing reads yet.
    pub fn skipParentheses(self: *Parser) Error!void {
        try self.expect(.l_paren, "expected (");
        var depth: u32 = 1;
        while (depth > 0) : (self.at += 1) {
            if (self.at >= self.tokens.len) return self.fail("unbalanced parentheses");
            if (self.is(.l_paren)) depth += 1;
            if (self.is(.r_paren)) depth -= 1;
        }
    }

    // TODO: keep attributes and `__extension__` in the tree once semantic analysis reads them.
    pub fn skipAttributes(self: *Parser) Error!void {
        while (true) {
            if (self.acceptKeyword(.__extension__)) continue;
            if (self.acceptKeyword(.__attribute__)) {
                const from = self.at;
                try self.skipParentheses();
                try self.keepLayoutAttribute(from);
                continue;
            }
            if (self.is(.l_bracket) and self.peek(1).is(.l_bracket)) {
                var depth: u32 = 0;
                while (self.at < self.tokens.len) {
                    if (self.is(.l_bracket)) depth += 1;
                    if (self.is(.r_bracket)) depth -= 1;
                    self.at += 1;
                    if (depth == 0) break;
                }
                continue;
            }
            return;
        }
    }

    fn keepLayoutAttribute(self: *Parser, from: u32) Error!void {
        const names = [_][]const u8{ "packed", "aligned", "mode", "vector_size", "transparent_union" };
        for (self.tokens[from..self.at], from..) |token, index| {
            const bare = std.mem.trim(u8, token.text, "_");
            for (names) |name| {
                if (!std.mem.eql(u8, bare, name)) continue;
                return self.add(.layout_attribute, @intCast(index), self.mark());
            }
        }
    }

    pub fn fail(self: *Parser, message: []const u8) Error {
        const found = self.peek(0);
        const line = if (found.kind == .end and self.tokens.len > 0) self.tokens[self.tokens.len - 1].line else found.line;
        self.diagnostic = .{ .line = line, .message = message, .near = found.text };
        return error.ParseFailed;
    }
};
