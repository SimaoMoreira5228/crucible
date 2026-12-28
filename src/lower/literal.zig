const std = @import("std");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const extended = @import("../sema/extended.zig");
const constant = @import("constant.zig");

const Context = context.Context;
const Error = context.Error;

// NOTE: how a literal's prefix says it is stored: `char`, `wchar_t`, `char16_t` or `char32_t`.
const Encoding = struct {
    type: types.Id,
    width: u8,
};

fn encodingOf(text: []const u8) Encoding {
    return switch (text[0]) {
        'L' => .{ .type = types.int_type, .width = 4 },
        'U' => .{ .type = types.unsigned_int, .width = 4 },
        'u' => if (text[1] == '8') .{ .type = types.char_type, .width = 1 } else .{ .type = types.unsigned_short, .width = 2 },
        else => .{ .type = types.char_type, .width = 1 },
    };
}

const Unit = struct {
    value: u32,
    // NOTE: a character, to be encoded, rather than a number an escape gave.
    character: bool,
};

fn digits(body: []const u8, at: *usize, base: u8, limit: usize) u32 {
    var value: u32 = 0;
    var count: usize = 0;
    while (at.* < body.len and count < limit) : (count += 1) {
        const digit = std.fmt.charToDigit(body[at.*], base) catch break;
        value = value *% base +% digit;
        at.* += 1;
    }
    return value;
}

// NOTE: the next character or escape. Source characters are UTF-8, which a narrow literal keeps byte by byte.
fn unit(body: []const u8, at: *usize, wide: bool) ?Unit {
    const first = body[at.*];
    if (first != '\\') {
        if (!wide or first < 0x80) {
            at.* += 1;
            return .{ .value = first, .character = false };
        }
        const length = std.unicode.utf8ByteSequenceLength(first) catch return null;
        if (at.* + length > body.len) return null;
        const value = std.unicode.utf8Decode(body[at.*..][0..length]) catch return null;
        at.* += length;
        return .{ .value = value, .character = true };
    }
    at.* += 1;
    if (at.* >= body.len) return null;
    const escape = body[at.*];
    at.* += 1;
    const value: u32 = switch (escape) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'a' => 7,
        'b' => 8,
        'f' => 12,
        'v' => 11,
        'e' => 27,
        '\\', '\'', '"', '?' => escape,
        'x' => digits(body, at, 16, body.len),
        '0'...'7' => blk: {
            at.* -= 1;
            break :blk digits(body, at, 8, 3);
        },
        'u', 'U' => return .{ .value = digits(body, at, 16, if (escape == 'u') 4 else 8), .character = true },
        else => return null,
    };
    return .{ .value = value, .character = false };
}

fn append(ctx: *Context, bytes: *std.ArrayList(u8), value: u32, width: u8) Error!void {
    for (0..width) |index| {
        try bytes.append(ctx.arena, @truncate(value >> @intCast(index * 8)));
    }
}

pub const String = struct {
    // NOTE: the elements in memory order, the terminating one included.
    bytes: []const u8,
    element: types.Id,
    width: u8,

    pub fn count(self: String) usize {
        return self.bytes.len / self.width;
    }

    pub fn at(self: String, index: usize) u32 {
        var value: u32 = 0;
        for (self.bytes[index * self.width ..][0..self.width], 0..) |byte, shift| {
            value |= @as(u32, byte) << @intCast(shift * 8);
        }
        return value;
    }
};

pub fn string(ctx: *Context, node: u32) Error!String {
    return stringAt(ctx, node, ctx.tree.nodes.items(.token)[node]);
}

// NOTE: the literals written together from the token `start`.
pub fn stringAt(ctx: *Context, node: u32, start: u32) Error!String {
    // NOTE: one wide literal among those written together makes the whole string wide.
    var encoding = encodingOf("\"");
    var index = start;
    while (index < ctx.tokens.len and ctx.tokens[index].kind == .string) : (index += 1) {
        const found = encodingOf(ctx.tokens[index].text);
        if (found.width > encoding.width) encoding = found;
    }

    var bytes: std.ArrayList(u8) = .empty;
    index = start;
    while (index < ctx.tokens.len and ctx.tokens[index].kind == .string) : (index += 1) {
        const text = ctx.tokens[index].text;
        const body = text[std.mem.findScalar(u8, text, '"').? + 1 .. text.len - 1];
        var at: usize = 0;
        while (at < body.len) {
            const found = unit(body, &at, encoding.width > 1) orelse return ctx.fail(node, "unsupported escape");
            if (found.character and encoding.width == 1) {
                var encoded: [4]u8 = undefined;
                const code = std.math.cast(u21, found.value) orelse return ctx.fail(node, "invalid character");
                const length = std.unicode.utf8Encode(code, &encoded) catch return ctx.fail(node, "invalid character");
                try bytes.appendSlice(ctx.arena, encoded[0..length]);
            } else if (found.character and encoding.width == 2 and found.value > 0xFFFF) {
                const rest = found.value - 0x10000;
                try append(ctx, &bytes, 0xD800 + (rest >> 10), 2);
                try append(ctx, &bytes, 0xDC00 + (rest & 0x3FF), 2);
            } else try append(ctx, &bytes, found.value, encoding.width);
        }
    }
    try append(ctx, &bytes, 0, encoding.width);
    return .{ .bytes = bytes.items, .element = encoding.type, .width = encoding.width };
}

fn character(ctx: *Context, node: u32, text: []const u8) Error!constant.Constant {
    const encoding = encodingOf(text);
    const open = std.mem.findScalar(u8, text, '\'').?;
    const body = text[open + 1 .. text.len - 1];
    if (body.len == 0) return ctx.fail(node, "empty character constant");
    var at: usize = 0;
    const found = unit(body, &at, open > 0) orelse return ctx.fail(node, "unsupported escape");
    if (at != body.len) return ctx.fail(node, "multiple character constants are not supported yet");
    // NOTE: a plain character constant is an `int` holding a `char`, which is signed here.
    if (open == 0) return .{ .value = @as(i8, @bitCast(@as(u8, @truncate(found.value)))), .type = types.int_type };
    const value: i64 = if (encoding.type == types.int_type) @as(i32, @bitCast(found.value)) else found.value;
    return .{ .value = value, .type = if (encoding.width == 1) types.unsigned_char else encoding.type };
}

pub fn integer(ctx: *Context, node: u32) Error!constant.Constant {
    const text = ctx.token(node).text;
    if (ctx.tag(node) == .character) return character(ctx, node, text);

    var spelled: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (byte != '\'') try spelled.append(ctx.arena, byte);
    }
    var rest: []const u8 = spelled.items;
    var unsigned = false;
    var longs: u8 = 0;
    while (rest.len > 0) {
        const last = std.ascii.toLower(rest[rest.len - 1]);
        if (last == 'u') unsigned = true else if (last == 'l') longs += 1 else break;
        rest = rest[0 .. rest.len - 1];
    }
    var base: u8 = 10;
    if (std.ascii.startsWithIgnoreCase(rest, "0x")) {
        base = 16;
        rest = rest[2..];
    } else if (std.ascii.startsWithIgnoreCase(rest, "0b")) {
        base = 2;
        rest = rest[2..];
    } else if (rest.len > 1 and rest[0] == '0') {
        base = 8;
        rest = rest[1..];
    }
    const value = std.fmt.parseInt(u64, rest, base) catch return ctx.fail(node, "invalid integer constant");

    // NOTE: the first type in the standard's list that holds the value.
    const candidates = [_]types.Id{
        types.int_type,      types.unsigned_int, types.long_type,
        types.unsigned_long, types.long_long,    types.unsigned_long_long,
    };
    for (candidates, 0..) |candidate, index| {
        const found = ctx.types.get(candidate);
        if (index / 2 < longs) continue;
        if (unsigned and found.signed) continue;
        if (!unsigned and !found.signed and base == 10) continue;
        const bits: u7 = @intCast(found.bits - @intFromBool(found.signed));
        if (bits >= 64 or value < @as(u64, 1) << @intCast(bits)) return .{ .value = @bitCast(value), .type = candidate };
    }
    return .{ .value = @bitCast(value), .type = types.unsigned_long_long };
}

pub fn isFloating(text: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(text, "0x")) return std.mem.findAny(u8, text, ".pP") != null;
    return std.mem.findAny(u8, text, ".eE") != null;
}

// NOTE: GNU writes an imaginary constant with an `i` or `j` among its suffixes.
pub fn isImaginary(text: []const u8) bool {
    var end = text.len;
    while (end > 0 and std.mem.findScalar(u8, "fFlLiIjJ", text[end - 1]) != null) : (end -= 1) {
        if (std.mem.findScalar(u8, "iIjJ", text[end - 1]) != null) return isFloating(text[0 .. end - 1]);
    }
    return false;
}

pub const Float = struct {
    value: f64,
    type: types.Id,
    // NOTE: the value of a `long double` literal, which `value` does not hold.
    wide: extended.Extended = .zero,
};

pub fn float(ctx: *Context, node: u32) Error!Float {
    var text = ctx.token(node).text;
    var kind = types.double_type;
    const imaginary = isImaginary(text);
    while (text.len > 0) : (text = text[0 .. text.len - 1]) {
        switch (std.ascii.toLower(text[text.len - 1])) {
            'f' => kind = types.float_type,
            'l' => kind = types.long_double,
            'i', 'j' => if (!imaginary) break,
            else => break,
        }
    }
    if (kind == types.long_double) {
        var spelled: std.ArrayList(u8) = .empty;
        for (text) |byte| {
            if (byte != '\'') try spelled.append(ctx.arena, byte);
        }
        const wide = extended.parse(ctx.arena, spelled.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCharacter => return ctx.fail(node, "unsupported floating constant"),
        };
        return .{ .value = 0, .type = kind, .wide = wide };
    }
    const value = std.fmt.parseFloat(f64, text) catch return ctx.fail(node, "unsupported floating constant");
    return .{ .value = if (kind == types.float_type) @as(f32, @floatCast(value)) else value, .type = kind };
}
