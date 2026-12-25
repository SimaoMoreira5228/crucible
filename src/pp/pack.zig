const std = @import("std");
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Token = @import("token.zig").Token;

// NOTE: from the token at `position` on, members are aligned to at most `alignment` bytes, or as usual when 0.
pub const Change = struct {
    position: u64,
    alignment: u32,
};

const Saved = struct {
    name: []const u8,
    alignment: u32,
};

// NOTE: follows `#pragma pack` through a preprocessed file. Returns the pragma it cannot make sense of.
pub fn changes(arena: std.mem.Allocator, pp: *const Preprocessor, out: *std.ArrayList(Change)) !?Token {
    var stack: std.ArrayList(Saved) = .empty;
    var current: u32 = 0;
    for (pp.pragmas.items) |pragma| {
        const tokens = pragma.tokens;
        if (tokens.len == 0 or !std.mem.eql(u8, tokens[0].text, "pack")) continue;
        if (tokens.len < 3 or !tokens[1].is(.l_paren) or !tokens[tokens.len - 1].is(.r_paren)) return tokens[0];

        var push = false;
        var pop = false;
        var name: []const u8 = "";
        var value: ?u32 = null;
        for (tokens[2 .. tokens.len - 1]) |token| {
            if (token.is(.comma)) continue;
            if (std.mem.eql(u8, token.text, "push")) {
                push = true;
            } else if (std.mem.eql(u8, token.text, "pop")) {
                pop = true;
            } else if (token.kind == .identifier) {
                name = token.text;
            } else {
                value = std.fmt.parseInt(u32, token.text, 0) catch return token;
                if (value.? > 16 or (value.? != 0 and !std.math.isPowerOfTwo(value.?))) return token;
            }
        }

        if (pop) {
            // NOTE: popping a name drops everything pushed after it as well.
            while (stack.pop()) |saved| {
                current = saved.alignment;
                if (name.len == 0 or std.mem.eql(u8, saved.name, name)) break;
            }
        } else if (push) {
            try stack.append(arena, .{ .name = name, .alignment = current });
        }
        if (value) |alignment| {
            current = alignment;
        } else if (!push and !pop) {
            current = 0;
        }
        try out.append(arena, .{ .position = pragma.position, .alignment = current });
    }
    return null;
}
