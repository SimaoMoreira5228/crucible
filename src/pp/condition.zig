const std = @import("std");
const Token = @import("token.zig").Token;
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Error = @import("preprocessor.zig").Error;

// NOTE: `#if` arithmetic is all in the widest integer types.
const Value = struct {
    bits: u64,
    unsigned: bool = false,

    fn signed(self: Value) i64 {
        return @bitCast(self.bits);
    }

    fn truth(self: Value) bool {
        return self.bits != 0;
    }

    fn fromBool(value: bool) Value {
        return .{ .bits = @intFromBool(value) };
    }
};

const Parser = struct {
    pp: *Preprocessor,
    tokens: []const Token,
    line: u32,
    at: usize = 0,
    // NOTE: non-zero inside an operand that is not evaluated, where dividing by zero is no error.
    dead: u32 = 0,

    fn take(self: *Parser) ?Token {
        if (self.at >= self.tokens.len) return null;
        self.at += 1;
        return self.tokens[self.at - 1];
    }

    fn accept(self: *Parser, text: []const u8) bool {
        if (self.at >= self.tokens.len or !std.mem.eql(u8, self.tokens[self.at].text, text)) return false;
        self.at += 1;
        return true;
    }

    fn expect(self: *Parser, text: []const u8) Error!void {
        if (!self.accept(text)) return self.pp.fail(self.line, "malformed #if expression");
    }

    fn conditional(self: *Parser) Error!Value {
        const condition = try self.binary(0);
        if (!self.accept("?")) return condition;

        if (!condition.truth()) self.dead += 1;
        const first = try self.conditional();
        if (!condition.truth()) self.dead -= 1;
        try self.expect(":");

        if (condition.truth()) self.dead += 1;
        const second = try self.conditional();
        if (condition.truth()) self.dead -= 1;

        var result = if (condition.truth()) first else second;
        result.unsigned = first.unsigned or second.unsigned;
        return result;
    }

    fn binary(self: *Parser, minimum: u8) Error!Value {
        var left = try self.unary();
        while (self.at < self.tokens.len) {
            const operator = self.tokens[self.at].text;
            const level = precedence(operator) orelse break;
            if (level < minimum) break;
            self.at += 1;

            const skipped = (std.mem.eql(u8, operator, "&&") and !left.truth()) or
                (std.mem.eql(u8, operator, "||") and left.truth());
            if (skipped) self.dead += 1;
            const right = try self.binary(level + 1);
            if (skipped) self.dead -= 1;
            left = try self.apply(operator, left, right);
        }
        return left;
    }

    fn apply(self: *Parser, operator: []const u8, a: Value, b: Value) Error!Value {
        const unsigned = a.unsigned or b.unsigned;
        const eql = std.mem.eql;
        if (eql(u8, operator, "&&")) return Value.fromBool(a.truth() and b.truth());
        if (eql(u8, operator, "||")) return Value.fromBool(a.truth() or b.truth());
        if (eql(u8, operator, "==")) return Value.fromBool(a.bits == b.bits);
        if (eql(u8, operator, "!=")) return Value.fromBool(a.bits != b.bits);
        if (eql(u8, operator, "<<")) return .{ .bits = a.bits << @truncate(b.bits), .unsigned = a.unsigned };
        if (eql(u8, operator, ">>")) {
            const shift: u6 = @truncate(b.bits);
            const bits = if (a.unsigned) a.bits >> shift else @as(u64, @bitCast(a.signed() >> shift));
            return .{ .bits = bits, .unsigned = a.unsigned };
        }
        if (eql(u8, operator, "<") or eql(u8, operator, ">") or eql(u8, operator, "<=") or
            eql(u8, operator, ">="))
        {
            const order = if (unsigned) std.math.order(a.bits, b.bits) else std.math.order(a.signed(), b.signed());
            const equal = operator.len == 2;
            const wanted: std.math.Order = if (operator[0] == '<') .lt else .gt;
            return Value.fromBool(order == wanted or (equal and order == .eq));
        }
        var result = Value{ .bits = 0, .unsigned = unsigned };
        switch (operator[0]) {
            '+' => result.bits = a.bits +% b.bits,
            '-' => result.bits = a.bits -% b.bits,
            '*' => result.bits = a.bits *% b.bits,
            '&' => result.bits = a.bits & b.bits,
            '|' => result.bits = a.bits | b.bits,
            '^' => result.bits = a.bits ^ b.bits,
            '/', '%' => {
                if (b.bits == 0) {
                    if (self.dead > 0) return result;
                    return self.pp.fail(self.line, "division by zero in #if");
                }
                const quotient = operator[0] == '/';
                if (unsigned) {
                    result.bits = if (quotient) a.bits / b.bits else a.bits % b.bits;
                } else if (b.signed() == -1) {
                    result.bits = if (quotient) 0 -% a.bits else 0;
                } else if (quotient) {
                    result.bits = @bitCast(@divTrunc(a.signed(), b.signed()));
                } else {
                    result.bits = @bitCast(@rem(a.signed(), b.signed()));
                }
            },
            else => unreachable,
        }
        return result;
    }

    fn unary(self: *Parser) Error!Value {
        const token = self.take() orelse return self.pp.fail(self.line, "missing operand in #if");
        switch (token.kind) {
            .number => return number(token.text) orelse self.pp.fail(self.line, "bad number in #if"),
            .character => return character(token.text),
            // NOTE: what is still a name after expansion counts as zero, apart from C23 `true`.
            .identifier => return Value.fromBool(std.mem.eql(u8, token.text, "true")),
            else => {},
        }
        if (token.is(.l_paren)) {
            const value = try self.conditional();
            try self.expect(")");
            return value;
        }
        var value = try self.unary();
        if (token.is(.bang)) return Value.fromBool(!value.truth());
        if (token.is(.tilde)) value.bits = ~value.bits;
        if (token.is(.minus)) value.bits = 0 -% value.bits;
        if (token.is(.tilde) or token.is(.minus) or token.is(.plus)) return value;
        return self.pp.fail(self.line, "bad operator in #if");
    }
};

fn precedence(operator: []const u8) ?u8 {
    const levels = [_][]const []const u8{
        &.{"||"},                   &.{"&&"},         &.{"|"},
        &.{"^"},                    &.{"&"},          &.{ "==", "!=" },
        &.{ "<", ">", "<=", ">=" }, &.{ "<<", ">>" }, &.{ "+", "-" },
        &.{ "*", "/", "%" },
    };
    for (levels, 0..) |operators, level| {
        for (operators) |candidate| {
            if (std.mem.eql(u8, operator, candidate)) return @intCast(level);
        }
    }
    return null;
}

fn number(text: []const u8) ?Value {
    var digits: [128]u8 = undefined;
    var length: usize = 0;
    for (text) |byte| {
        if (byte == '\'') continue;
        if (length == digits.len) return null;
        digits[length] = byte;
        length += 1;
    }
    var rest: []const u8 = digits[0..length];
    var unsigned = false;
    while (rest.len > 0) {
        const last = std.ascii.toLower(rest[rest.len - 1]);
        if (last == 'u') unsigned = true else if (last != 'l') break;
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
    const bits = std.fmt.parseInt(u64, rest, base) catch return null;
    return .{ .bits = bits, .unsigned = unsigned or bits > std.math.maxInt(i64) };
}

fn element(body: []const u8, at: *usize) u64 {
    const first = body[at.*];
    at.* += 1;
    if (first != '\\' or at.* >= body.len) {
        if (first < 0x80) return first;
        const length = std.unicode.utf8ByteSequenceLength(first) catch return first;
        if (at.* - 1 + length > body.len) return first;
        const point = std.unicode.utf8Decode(body[at.* - 1 ..][0..length]) catch return first;
        at.* += length - 1;
        return point;
    }

    const escape = body[at.*];
    at.* += 1;
    const base: u8, const limit: usize = switch (escape) {
        'x' => .{ 16, body.len },
        'u' => .{ 16, 4 },
        'U' => .{ 16, 8 },
        '0'...'7' => blk: {
            at.* -= 1;
            break :blk .{ 8, 3 };
        },
        'n' => return '\n',
        't' => return '\t',
        'r' => return '\r',
        'a' => return 7,
        'b' => return 8,
        'f' => return 12,
        'v' => return 11,
        'e' => return 27,
        else => return escape,
    };
    var value: u64 = 0;
    var count: usize = 0;
    while (at.* < body.len and count < limit) : (count += 1) {
        const digit = std.fmt.charToDigit(body[at.*], base) catch break;
        value = value *% base +% digit;
        at.* += 1;
    }
    return value;
}

fn character(text: []const u8) Value {
    const open = std.mem.findScalar(u8, text, '\'') orelse return .{ .bits = 0 };
    const body = text[open + 1 .. text.len - 1];
    var at: usize = 0;
    if (open > 0) {
        const value = if (body.len > 0) element(body, &at) else 0;
        // NOTE: `char16_t` and `char32_t` are unsigned, and so is `char8_t`; `wchar_t` is not on these targets.
        return .{ .bits = value, .unsigned = text[0] != 'L' };
    }

    // NOTE: GCC packs several characters into an `int`, the first one highest.
    var packed_value: u64 = 0;
    var count: usize = 0;
    while (at < body.len) : (count += 1) {
        packed_value = (packed_value << 8) | (element(body, &at) & 0xff);
    }
    // NOTE: plain `char` is signed on the targets so far.
    const narrowed: i64 = if (count == 1)
        @as(i8, @bitCast(@as(u8, @truncate(packed_value))))
    else
        @as(i32, @bitCast(@as(u32, @truncate(packed_value))));
    return .{ .bits = @bitCast(narrowed) };
}

// NOTE: `tokens` are the directive's, after `defined` and macros have been dealt with.
pub fn evaluate(pp: *Preprocessor, tokens: []const Token, line: u32) Error!bool {
    var parser = Parser{ .pp = pp, .tokens = tokens, .line = line };
    const value = try parser.conditional();
    if (parser.at != tokens.len) return pp.fail(line, "trailing tokens in #if");
    return value.truth();
}
