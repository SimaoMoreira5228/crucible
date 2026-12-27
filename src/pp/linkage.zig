const std = @import("std");
const ast = @import("../parse/ast.zig");
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Token = @import("token.zig").Token;

// NOTE: from the token at `position` on, declarations naming no visibility get this one.
pub const Change = struct {
    position: u64,
    visibility: ?ast.Visibility,
};

pub const Linkage = struct {
    visibility: std.ArrayList(Change) = .empty,
    weak: std.ArrayList(Token) = .empty,
};

// NOTE: follows `#pragma weak` and `#pragma GCC visibility`. Returns the pragma it cannot make sense of.
pub fn collect(arena: std.mem.Allocator, pp: *const Preprocessor, out: *Linkage) !?Token {
    var stack: std.ArrayList(?ast.Visibility) = .empty;
    var current: ?ast.Visibility = null;

    for (pp.pragmas.items) |pragma| {
        const tokens = pragma.tokens;
        if (tokens.len == 0) continue;

        if (std.mem.eql(u8, tokens[0].text, "weak")) {
            if (tokens.len != 2 or tokens[1].kind != .identifier) return tokens[0];
            try out.weak.append(arena, tokens[1]);
            continue;
        }

        if (tokens.len < 3 or !std.mem.eql(u8, tokens[0].text, "GCC")) continue;
        if (!std.mem.eql(u8, tokens[1].text, "visibility")) continue;

        if (std.mem.eql(u8, tokens[2].text, "pop")) {
            if (tokens.len != 3) return tokens[2];
            current = stack.pop() orelse return tokens[2];
        } else {
            if (tokens.len != 6 or !std.mem.eql(u8, tokens[2].text, "push")) return tokens[2];
            if (!tokens[3].is(.l_paren) or !tokens[5].is(.r_paren)) return tokens[2];
            try stack.append(arena, current);
            current = parse(tokens[4].text) orelse return tokens[4];
        }

        try out.visibility.append(arena, .{ .position = pragma.position, .visibility = current });
    }

    return null;
}

fn parse(name: []const u8) ?ast.Visibility {
    if (std.mem.eql(u8, name, "default")) return .default;
    if (std.mem.eql(u8, name, "protected")) return .protected;
    if (std.mem.eql(u8, name, "hidden") or std.mem.eql(u8, name, "internal")) return .hidden;
    return null;
}
