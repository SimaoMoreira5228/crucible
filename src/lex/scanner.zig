const std = @import("std");
const token = @import("token.zig");

const Token = token.Token;
const Kind = token.Kind;
const Punctuator = token.Punctuator;
const Flags = token.Flags;

const Match = struct {
    punctuator: Punctuator,
    len: u8,
};

fn one(punctuator: Punctuator) Match {
    return .{ .punctuator = punctuator, .len = 1 };
}

fn two(punctuator: Punctuator) Match {
    return .{ .punctuator = punctuator, .len = 2 };
}

fn three(punctuator: Punctuator) Match {
    return .{ .punctuator = punctuator, .len = 3 };
}

fn matchPunctuator(text: []const u8) ?Match {
    const second: u8 = if (text.len > 1) text[1] else 0;
    const third: u8 = if (text.len > 2) text[2] else 0;
    return switch (text[0]) {
        '[' => one(.l_bracket),
        ']' => one(.r_bracket),
        '(' => one(.l_paren),
        ')' => one(.r_paren),
        '{' => one(.l_brace),
        '}' => one(.r_brace),
        '~' => one(.tilde),
        '?' => one(.question),
        ';' => one(.semicolon),
        ',' => one(.comma),
        '.' => if (second == '.' and third == '.') three(.ellipsis) else one(.period),
        '-' => switch (second) {
            '>' => two(.arrow),
            '-' => two(.minus_minus),
            '=' => two(.minus_equal),
            else => one(.minus),
        },
        '+' => switch (second) {
            '+' => two(.plus_plus),
            '=' => two(.plus_equal),
            else => one(.plus),
        },
        '&' => switch (second) {
            '&' => two(.amp_amp),
            '=' => two(.amp_equal),
            else => one(.amp),
        },
        '|' => switch (second) {
            '|' => two(.pipe_pipe),
            '=' => two(.pipe_equal),
            else => one(.pipe),
        },
        '*' => if (second == '=') two(.star_equal) else one(.star),
        '/' => if (second == '=') two(.slash_equal) else one(.slash),
        '^' => if (second == '=') two(.caret_equal) else one(.caret),
        '!' => if (second == '=') two(.bang_equal) else one(.bang),
        '=' => if (second == '=') two(.equal_equal) else one(.equal),
        '<' => switch (second) {
            '<' => if (third == '=') three(.less_less_equal) else two(.less_less),
            '=' => two(.less_equal),
            ':' => two(.l_bracket),
            '%' => two(.l_brace),
            else => one(.less),
        },
        '>' => switch (second) {
            '>' => if (third == '=') three(.greater_greater_equal) else two(.greater_greater),
            '=' => two(.greater_equal),
            else => one(.greater),
        },
        '%' => switch (second) {
            '=' => two(.percent_equal),
            '>' => two(.r_brace),
            ':' => if (third == '%' and text.len > 3 and text[3] == ':')
                .{ .punctuator = .hash_hash, .len = 4 }
            else
                two(.hash),
            else => one(.percent),
        },
        ':' => switch (second) {
            '>' => two(.r_bracket),
            ':' => two(.colon_colon),
            else => one(.colon),
        },
        '#' => if (second == '#') two(.hash_hash) else one(.hash),
        else => null,
    };
}

const identifier_bytes: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (&table, 0..) |*entry, byte| {
        entry.* = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
    }
    break :blk table;
};

// NOTE: searching for one byte is vectorized, searching for two is not.
fn findCommentEnd(text: []const u8, from: usize) ?usize {
    var at = from + 1;
    while (std.mem.findScalarPos(u8, text, at, '/')) |slash| {
        if (text[slash - 1] == '*') return slash - 1;
        at = slash + 1;
    }
    return null;
}

pub const Scanner = struct {
    // NOTE: spliced text, at most 4 GiB.
    text: []const u8,
    at: usize = 0,
    starts_line: bool = true,

    pub fn next(self: *Scanner) Token {
        var flags = Flags{};
        if (self.skipBlank(&flags)) |unterminated| return self.finish(unterminated, .unterminated_comment, flags);
        flags.starts_line = self.starts_line;

        const start = self.at;
        if (start >= self.text.len) return self.finish(start, .end, flags);
        self.starts_line = false;

        const first = self.text[start];
        if (std.ascii.isDigit(first) or (first == '.' and std.ascii.isDigit(self.peek(1)))) {
            self.scanNumber();
            return self.finish(start, .number, flags);
        }
        if (self.quotedPrefix()) |prefix| {
            self.at += prefix;
            return self.finish(start, self.scanQuoted(), flags);
        }
        if (self.identifierLength()) |_| {
            while (true) {
                while (self.at < self.text.len and identifier_bytes[self.text[self.at]]) self.at += 1;
                self.at += self.identifierLength() orelse break;
            }
            return self.finish(start, .identifier, flags);
        }
        if (matchPunctuator(self.text[start..])) |found| {
            self.at += found.len;
            var result = self.finish(start, .punctuator, flags);
            result.punctuator = found.punctuator;
            return result;
        }
        self.at += 1;
        return self.finish(start, .other, flags);
    }

    fn finish(self: *const Scanner, start: usize, kind: Kind, flags: Flags) Token {
        return .{
            .offset = @intCast(start),
            .len = @intCast(self.at - start),
            .kind = kind,
            .flags = flags,
        };
    }

    fn peek(self: *const Scanner, ahead: usize) u8 {
        return if (self.at + ahead < self.text.len) self.text[self.at + ahead] else 0;
    }

    // NOTE: returns where an unterminated block comment began.
    fn skipBlank(self: *Scanner, flags: *Flags) ?usize {
        while (self.at < self.text.len) {
            switch (self.text[self.at]) {
                '\n' => {
                    self.at += 1;
                    self.starts_line = true;
                },
                ' ', '\t', '\r', 0x0b, 0x0c => self.at += 1,
                '/' => switch (self.peek(1)) {
                    '/' => self.at = std.mem.findScalarPos(u8, self.text, self.at, '\n') orelse self.text.len,
                    '*' => {
                        const start = self.at;
                        const close = findCommentEnd(self.text, start + 2) orelse {
                            self.at = self.text.len;
                            return start;
                        };
                        self.at = close + 2;
                    },
                    else => return null,
                },
                else => return null,
            }
            flags.after_space = true;
        }
        return null;
    }

    fn scanNumber(self: *Scanner) void {
        self.at += 1;
        while (self.at < self.text.len) {
            const byte = self.text[self.at];
            const exponent = byte == 'e' or byte == 'E' or byte == 'p' or byte == 'P';
            if (exponent and (self.peek(1) == '+' or self.peek(1) == '-')) {
                self.at += 2;
                continue;
            }
            if (byte == '.') {
                self.at += 1;
                continue;
            }
            // NOTE: a C23 digit separator has to sit between two digits or letters.
            if (byte == '\'' and (std.ascii.isAlphanumeric(self.peek(1)) or self.peek(1) == '_')) {
                self.at += 2;
                continue;
            }
            self.at += self.identifierLength() orelse return;
        }
    }

    fn quotedPrefix(self: *const Scanner) ?usize {
        const length: usize = switch (self.peek(0)) {
            '"', '\'' => return 0,
            'L', 'U' => 1,
            'u' => if (self.peek(1) == '8') 2 else 1,
            else => return null,
        };
        return switch (self.peek(length)) {
            '"', '\'' => length,
            else => null,
        };
    }

    fn scanQuoted(self: *Scanner) Kind {
        const quote = self.text[self.at];
        self.at += 1;
        while (self.at < self.text.len and self.text[self.at] != '\n') {
            const byte = self.text[self.at];
            self.at += 1;
            if (byte == quote) return if (quote == '"') .string else .character;
            if (byte == '\\' and self.at < self.text.len and self.text[self.at] != '\n') self.at += 1;
        }
        return if (quote == '"') .unterminated_string else .unterminated_character;
    }

    // NOTE: `$` is a GNU extension. Bytes past ASCII are accepted without checking the Unicode ranges.
    fn identifierLength(self: *const Scanner) ?usize {
        const byte = self.peek(0);
        if (identifier_bytes[byte]) return 1;
        if (byte != '\\') return null;
        const digits: usize = switch (self.peek(1)) {
            'u' => 4,
            'U' => 8,
            else => return null,
        };
        for (0..digits) |index| {
            if (!std.ascii.isHex(self.peek(2 + index))) return null;
        }
        return 2 + digits;
    }
};
