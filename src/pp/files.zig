const std = @import("std");
const Token = @import("token.zig").Token;
const Source = @import("../lex/source.zig").Source;
const Scanner = @import("../lex/scanner.zig").Scanner;
const Identifiers = @import("../lex/identifiers.zig").Identifiers;
const Id = @import("../lex/identifiers.zig").Id;

pub const File = struct {
    path: []const u8,
    tokens: []const Token,
    // NOTE: immutable content identity for preprocessing capsules.
    content_id: [32]u8 = std.mem.zeroes([32]u8),
    // NOTE: the include directory the file was found in, where `#include_next` carries on from.
    directory: ?usize = null,
    // NOTE: the macro whose definition makes including the file again do nothing.
    guard: ?Id = null,
    once: bool = false,
};

fn scan(
    arena: std.mem.Allocator,
    bytes: []const u8,
    tokens: *std.ArrayList(Token),
) !void {
    const source = try Source.init(arena, bytes);
    var scanner = Scanner{ .text = source.text };
    try tokens.ensureTotalCapacity(arena, source.text.len / 6);

    var line: u32 = 1;
    var counted: usize = 0;
    var splice: usize = 0;
    while (true) {
        const found = scanner.next();
        if (found.kind == .end) break;

        line += @intCast(std.mem.countScalar(u8, source.text[counted..found.offset], '\n'));
        counted = found.offset;
        while (splice < source.splices.len and source.splices[splice].offset <= found.offset) splice += 1;

        const text = source.text[found.offset..][0..found.len];
        const token = Token{
            .kind = found.kind,
            .punctuator = found.punctuator,
            .flags = .{ .starts_line = found.flags.starts_line, .after_space = found.flags.after_space },
            .text = text,
            .line = line + @as(u32, @intCast(splice)),
        };
        try tokens.append(arena, token);
    }
}

pub fn tokenizeRaw(arena: std.mem.Allocator, bytes: []const u8) ![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    try scan(arena, bytes, &tokens);
    return tokens.items;
}

pub fn bindIdentifiers(
    arena: std.mem.Allocator,
    identifiers: *Identifiers,
    gpa: std.mem.Allocator,
    raw: []const Token,
) ![]const Token {
    const tokens = try arena.dupe(Token, raw);
    for (tokens) |*token| {
        if (token.kind == .identifier) token.id = try identifiers.intern(gpa, token.text);
    }
    return tokens;
}

// NOTE: everything allocated here lives as long as the translation unit, so `arena` is never freed piecemeal.
pub fn tokenize(
    arena: std.mem.Allocator,
    identifiers: *Identifiers,
    gpa: std.mem.Allocator,
    bytes: []const u8,
) ![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    try scan(arena, bytes, &tokens);
    for (tokens.items) |*token| {
        if (token.kind == .identifier) token.id = try identifiers.intern(gpa, token.text);
    }
    return tokens.items;
}

// NOTE: a `#` alone on its line is a null directive, so the name must be on the same line.
pub fn includeGuard(all: []const Token) ?Id {
    var first: usize = 0;
    while (first + 1 < all.len and all[first].isDirectiveStart() and all[first + 1].flags.starts_line) first += 1;

    const tokens = all[first..];
    if (tokens.len < 6 or !tokens[0].isDirectiveStart()) return null;
    if (!std.mem.eql(u8, tokens[1].text, "ifndef") or tokens[2].kind != .identifier) return null;
    if (tokens[2].flags.starts_line) return null;

    var depth: usize = 0;
    for (tokens, 0..) |token, index| {
        if (!token.isDirectiveStart() or index + 1 >= tokens.len or tokens[index + 1].flags.starts_line) continue;
        const name = tokens[index + 1].text;
        if (std.mem.startsWith(u8, name, "if")) {
            depth += 1;
        } else if (std.mem.startsWith(u8, name, "el")) {
            if (depth == 1) return null;
        } else if (std.mem.eql(u8, name, "endif")) {
            if (depth == 0) return null;
            depth -= 1;
            if (depth != 0) continue;
            for (tokens[index + 2 ..]) |rest| {
                if (rest.flags.starts_line) return null;
            }
            return tokens[2].id;
        }
    }
    return null;
}
