const std = @import("std");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");

const Context = context.Context;
const Error = context.Error;

fn element(body: []const u8, at: *usize) ?u8 {
    const first = body[at.*];
    at.* += 1;
    if (first != '\\') return first;
    if (at.* >= body.len) return null;
    const escape = body[at.*];
    at.* += 1;
    switch (escape) {
        'n' => return '\n',
        't' => return '\t',
        'r' => return '\r',
        'a' => return 7,
        'b' => return 8,
        'f' => return 12,
        'v' => return 11,
        'e' => return 27,
        '\\', '\'', '"', '?' => return escape,
        'x', '0'...'7' => {
            const base: u8 = if (escape == 'x') 16 else 8;
            if (escape != 'x') at.* -= 1;
            var value: u8 = 0;
            var count: usize = 0;
            while (at.* < body.len and (base == 16 or count < 3)) : (count += 1) {
                const digit = std.fmt.charToDigit(body[at.*], base) catch break;
                value = value *% base +% digit;
                at.* += 1;
            }
            return value;
        },
        else => return null,
    }
}

pub fn string(ctx: *Context, node: u32) Error![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var index = ctx.tree.nodes.items(.token)[node];
    while (index < ctx.tokens.len and ctx.tokens[index].kind == .string) : (index += 1) {
        const text = ctx.tokens[index].text;
        if (text[0] != '"' and !std.mem.startsWith(u8, text, "u8\"")) return ctx.fail(node, "wide strings are not supported yet");
        const body = text[std.mem.findScalar(u8, text, '"').? + 1 .. text.len - 1];
        var at: usize = 0;
        while (at < body.len) {
            const byte = element(body, &at) orelse return ctx.fail(node, "unsupported escape");
            try bytes.append(ctx.arena, byte);
        }
    }
    try bytes.append(ctx.arena, 0);
    return bytes.items;
}

pub fn integer(ctx: *Context, node: u32) Error!constant.Constant {
    const text = ctx.token(node).text;
    if (ctx.tag(node) == .character) {
        if (text[0] != '\'') return ctx.fail(node, "wide characters are not supported yet");
        const body = text[1 .. text.len - 1];
        var at: usize = 0;
        if (body.len == 0) return ctx.fail(node, "empty character constant");
        const byte = element(body, &at) orelse return ctx.fail(node, "unsupported escape");
        if (at != body.len) return ctx.fail(node, "multiple character constants are not supported yet");
        return .{ .value = @as(i8, @bitCast(byte)), .type = types.int_type };
    }

    var digits: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (byte != '\'') try digits.append(ctx.arena, byte);
    }
    var rest: []const u8 = digits.items;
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

pub const Float = struct {
    value: f64,
    type: types.Id,
};

pub fn float(ctx: *Context, node: u32) Error!Float {
    var text = ctx.token(node).text;
    var kind = types.double_type;
    switch (std.ascii.toLower(text[text.len - 1])) {
        'f' => kind = types.float_type,
        'l' => kind = types.long_double,
        else => {},
    }
    if (kind != types.double_type) text = text[0 .. text.len - 1];
    const value = std.fmt.parseFloat(f64, text) catch return ctx.fail(node, "unsupported floating constant");
    return .{ .value = if (kind == types.float_type) @as(f32, @floatCast(value)) else value, .type = kind };
}
