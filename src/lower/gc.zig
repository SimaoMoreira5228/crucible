const std = @import("std");
const c = @import("ingot");
const pp = @import("../pp/preprocessor.zig");
const Token = @import("../pp/token.zig").Token;

pub const Barrier = struct {
    function: []const u8,
    flag: []const u8,
};

pub const Strategy = struct {
    name: []const u8,
    poll: ?[]const u8 = null,
    load: ?Barrier = null,
    store: ?Barrier = null,
    line: u32 = 0,
    file: u16 = 0,
};

pub const Diagnostic = struct {
    file: u16 = 0,
    line: u32 = 0,
    message: []const u8 = "",
};

pub fn find(strategies: []const Strategy, name: []const u8) ?*const Strategy {
    for (strategies) |*strategy| {
        if (std.mem.eql(u8, strategy.name, name)) return strategy;
    }
    return null;
}

fn sameBarrier(a: ?Barrier, b: ?Barrier) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?.function, b.?.function) and std.mem.eql(u8, a.?.flag, b.?.flag);
}

fn sameStrategy(a: Strategy, b: Strategy) bool {
    if (a.poll == null or b.poll == null) {
        if (a.poll != null or b.poll != null) return false;
    } else if (!std.mem.eql(u8, a.poll.?, b.poll.?)) return false;
    return sameBarrier(a.load, b.load) and sameBarrier(a.store, b.store);
}

pub fn parsePragmas(
    arena: std.mem.Allocator,
    pragmas: []const pp.Pragma,
    out: *std.ArrayList(Strategy),
) error{OutOfMemory}!?Diagnostic {
    for (pragmas) |pragma| {
        const tokens = pragma.tokens;
        if (tokens.len < 2 or !std.mem.eql(u8, tokens[0].text, "ingot") or
            !std.mem.eql(u8, tokens[1].text, "gc_strategy")) continue;
        var parser = Parser{ .arena = arena, .tokens = tokens, .at = 2 };
        const strategy = parser.parse() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return parser.diagnostic,
        };
        var duplicate = false;
        for (out.items) |existing| {
            if (!std.mem.eql(u8, existing.name, strategy.name)) continue;
            if (!sameStrategy(existing, strategy)) {
                return .{
                    .file = strategy.file,
                    .line = strategy.line,
                    .message = try std.fmt.allocPrint(
                        arena,
                        "conflicting redefinition of gc strategy {s}",
                        .{strategy.name},
                    ),
                };
            }
            duplicate = true;
            break;
        }
        if (!duplicate) try out.append(arena, strategy);
    }
    return null;
}

const ParseError = error{ Invalid, OutOfMemory };

const Parser = struct {
    arena: std.mem.Allocator,
    tokens: []const Token,
    at: usize,
    diagnostic: Diagnostic = .{},

    fn current(self: *const Parser) Token {
        return if (self.at < self.tokens.len) self.tokens[self.at] else self.tokens[self.tokens.len - 1];
    }

    fn fail(self: *Parser, message: []const u8) ParseError {
        const token = self.current();
        self.diagnostic = .{ .file = token.file, .line = token.line, .message = message };
        return error.Invalid;
    }

    fn failFmt(self: *Parser, comptime fmt: []const u8, args: anytype) ParseError {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch return error.OutOfMemory;
        return self.fail(message);
    }

    fn symbol(self: *Parser, what: []const u8) ParseError![]const u8 {
        if (self.at >= self.tokens.len) return self.failFmt("expected {s} in gc_strategy pragma", .{what});
        const token = self.tokens[self.at];
        self.at += 1;
        if (token.kind == .identifier) return token.text;
        if (token.kind == .string and token.text.len >= 2) {
            const text = token.text[1 .. token.text.len - 1];
            if (text.len > 0) return text;
        }
        return self.failFmt("expected {s} in gc_strategy pragma", .{what});
    }

    fn punctuator(self: *Parser, value: @import("../lex/token.zig").Punctuator, what: []const u8) ParseError!void {
        if (self.at >= self.tokens.len or !self.tokens[self.at].is(value)) {
            return self.failFmt("expected {s} in gc_strategy pragma", .{what});
        }
        self.at += 1;
    }

    fn option(self: *Parser, what: []const u8) ParseError!void {
        if (self.at >= self.tokens.len or !self.tokens[self.at].is(.l_paren)) return self.fail(what);
        self.at += 1;
    }

    fn parse(self: *Parser) ParseError!Strategy {
        const name_token = self.current();
        const name = try self.symbol("a strategy name");
        const line = name_token.line;
        const file = name_token.file;
        var poll: ?[]const u8 = null;
        var load: ?Barrier = null;
        var store: ?Barrier = null;
        while (self.at < self.tokens.len) {
            const field = self.current();
            if (field.kind != .identifier) return self.fail("expected a gc_strategy option");
            self.at += 1;
            if (std.mem.eql(u8, field.text, "poll")) {
                if (poll != null) return self.fail("duplicate poll option in gc_strategy pragma");
                try self.option("expected ( after poll");
                poll = try self.symbol("a poll symbol");
                try self.punctuator(.r_paren, ") after poll symbol");
            } else if (std.mem.eql(u8, field.text, "load") or std.mem.eql(u8, field.text, "store")) {
                const is_load = std.mem.eql(u8, field.text, "load");
                if ((is_load and load != null) or (!is_load and store != null)) {
                    return self.failFmt("duplicate {s} option in gc_strategy pragma", .{field.text});
                }
                try self.option("expected ( after barrier option");
                const function = try self.symbol("a barrier symbol");
                if (self.at < self.tokens.len and self.tokens[self.at].kind == .identifier and
                    std.mem.eql(u8, self.tokens[self.at].text, "when"))
                {
                    self.at += 1;
                } else if (self.at < self.tokens.len and self.tokens[self.at].is(.comma)) {
                    self.at += 1;
                } else {
                    return self.fail("expected when or , in gc_strategy barrier");
                }
                const flag = try self.symbol("a barrier flag symbol");
                try self.punctuator(.r_paren, ") after barrier");
                if (is_load) load = .{ .function = function, .flag = flag } else store = .{ .function = function, .flag = flag };
            } else {
                return self.failFmt("unsupported gc_strategy option {s}", .{field.text});
            }
        }
        return .{ .name = name, .poll = poll, .load = load, .store = store, .line = line, .file = file };
    }
};

pub fn registerModule(
    arena: std.mem.Allocator,
    module: *c.ig_module,
    strategies: []const Strategy,
) error{OutOfMemory}!?Diagnostic {
    for (strategies) |strategy| {
        const name = try arena.dupeSentinel(u8, strategy.name, 0);
        const poll = if (strategy.poll) |symbol| try arena.dupeSentinel(u8, symbol, 0) else null;
        const load_barrier = if (strategy.load) |hooks| try arena.dupeSentinel(u8, hooks.function, 0) else null;
        const load_flag = if (strategy.load) |hooks| try arena.dupeSentinel(u8, hooks.flag, 0) else null;
        const store_barrier = if (strategy.store) |hooks| try arena.dupeSentinel(u8, hooks.function, 0) else null;
        const store_flag = if (strategy.store) |hooks| try arena.dupeSentinel(u8, hooks.flag, 0) else null;
        const desc = c.ig_gc_strategy_desc{
            .name = name.ptr,
            .poll = if (poll) |value| value.ptr else null,
            .load_barrier = if (load_barrier) |value| value.ptr else null,
            .load_flag = if (load_flag) |value| value.ptr else null,
            .store_barrier = if (store_barrier) |value| value.ptr else null,
            .store_flag = if (store_flag) |value| value.ptr else null,
        };
        if (c.ig_module_add_gc_strategy(module, &desc) != c.IG_OK) {
            return .{
                .file = strategy.file,
                .line = strategy.line,
                .message = try std.fmt.allocPrint(arena, "invalid gc strategy {s}", .{strategy.name}),
            };
        }
    }
    return null;
}
