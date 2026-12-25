const std = @import("std");
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Token = @import("token.zig").Token;

fn wordLike(token: Token) bool {
    return token.kind == .identifier or token.kind == .number;
}

// NOTE: whether writing the two with nothing between could make one token of them.
fn wouldJoin(left: Token, right: Token) bool {
    if (wordLike(left)) return wordLike(right) or right.kind == .string or right.kind == .character;
    if (left.kind != .punctuator) return false;
    // NOTE: a `.` before a digit starts a number.
    return right.kind == .punctuator or (right.kind == .number and std.mem.eql(u8, left.text, "."));
}

fn pragma(writer: *std.Io.Writer, tokens: []const Token) !void {
    try writer.writeAll("\n#pragma");
    for (tokens) |token| {
        try writer.print(" {s}", .{token.text});
    }
    try writer.writeByte('\n');
}

// NOTE: `-E` output: the tokens in their lines, with a marker where they come from another file.
pub fn write(writer: *std.Io.Writer, pp: *const Preprocessor, tokens: []const Token) !void {
    var file: ?u16 = null;
    var line: u32 = 0;
    var previous: ?Token = null;
    var pending: usize = 0;
    for (tokens, 0..) |token, index| {
        while (pending < pp.pragmas.items.len and pp.pragmas.items[pending].position <= index) : (pending += 1) {
            try pragma(writer, pp.pragmas.items[pending].tokens);
            previous = null;
        }
        if (file != token.file) {
            const name = if (token.file < pp.file_names.items.len) pp.file_names.items[token.file] else "";
            try writer.print("\n# {d} \"{s}\"\n", .{ token.line, name });
            previous = null;
        } else if (line != token.line) {
            try writer.writeByte('\n');
            previous = null;
        }
        file = token.file;
        line = token.line;
        if (previous) |before| {
            if (token.flags.after_space or wouldJoin(before, token)) try writer.writeByte(' ');
        }
        try writer.writeAll(token.text);
        previous = token;
    }
    try writer.writeByte('\n');
}
