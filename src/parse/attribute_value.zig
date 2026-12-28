const std = @import("std");
const Token = @import("../pp/token.zig").Token;

// NOTE: the value of an attribute argument made of numbers, arithmetic and sizes of built-in types, or null
// for anything else, which needs types only lowering knows. The sizes are those of LP64, as `long` is here.
pub fn evaluate(tokens: []const Token) ?u32 {
    var reader = Reader{ .tokens = tokens };
    const value = reader.sum() orelse return null;
    if (reader.at != tokens.len) return null;
    return std.math.cast(u32, value);
}

const max_depth = 32;

const Reader = struct {
    tokens: []const Token,
    at: usize = 0,
    depth: u32 = 0,

    fn sum(self: *Reader) ?u64 {
        var value = self.product() orelse return null;
        while (self.at < self.tokens.len) {
            if (self.take(.plus)) {
                value = std.math.add(u64, value, self.product() orelse return null) catch return null;
            } else if (self.take(.minus)) {
                value = std.math.sub(u64, value, self.product() orelse return null) catch return null;
            } else break;
        }
        return value;
    }

    fn product(self: *Reader) ?u64 {
        var value = self.operand() orelse return null;
        while (self.at < self.tokens.len) {
            if (self.take(.star)) {
                value = std.math.mul(u64, value, self.operand() orelse return null) catch return null;
            } else if (self.take(.slash)) {
                value = std.math.divTrunc(u64, value, self.operand() orelse return null) catch return null;
            } else break;
        }
        return value;
    }

    fn operand(self: *Reader) ?u64 {
        if (self.depth == max_depth) return null;
        self.depth += 1;
        defer self.depth -= 1;
        if (self.take(.l_paren)) {
            const value = self.sum() orelse return null;
            return if (self.take(.r_paren)) value else null;
        }
        if (self.at == self.tokens.len) return null;
        const token = self.tokens[self.at];
        self.at += 1;
        const word = std.mem.trim(u8, token.text, "_");
        if (std.mem.eql(u8, word, "sizeof") or std.mem.eql(u8, word, "alignof")) return self.typeSize();
        return std.fmt.parseInt(u64, std.mem.trimEnd(u8, token.text, "uUlL"), 0) catch null;
    }

    fn typeSize(self: *Reader) ?u64 {
        if (!self.take(.l_paren)) return null;
        const words = [_]struct { []const u8, u64 }{
            .{ "char", 1 }, .{ "_Bool", 1 }, .{ "short", 2 },  .{ "float", 4 },    .{ "double", 8 },
            .{ "long", 8 }, .{ "int", 0 },   .{ "signed", 0 }, .{ "unsigned", 0 }, .{ "__int128", 16 },
        };
        var size: u64 = 0;
        var long = false;
        var seen = false;
        next: while (self.at < self.tokens.len and self.tokens[self.at].kind == .identifier) {
            const text = self.tokens[self.at].text;
            for (words) |entry| {
                if (!std.mem.eql(u8, text, entry[0])) continue;
                // NOTE: `long double` is the one pair that is not the size of one of its words.
                size = if (long and std.mem.eql(u8, text, "double")) 16 else if (entry[1] != 0) entry[1] else size;
                long = long or std.mem.eql(u8, text, "long");
                seen = true;
                self.at += 1;
                continue :next;
            }
            return null;
        }
        if (!seen) return null;
        if (size == 0) size = 4;
        while (self.take(.star)) size = 8;
        return if (self.take(.r_paren)) size else null;
    }

    fn take(self: *Reader, wanted: anytype) bool {
        if (self.at == self.tokens.len or !self.tokens[self.at].is(wanted)) return false;
        self.at += 1;
        return true;
    }
};
