const std = @import("std");
const Token = @import("token.zig").Token;
const Id = @import("../lex/identifiers.zig").Id;
const expand = @import("expand.zig");
const preprocessor = @import("preprocessor.zig");

const Preprocessor = preprocessor.Preprocessor;
const Error = preprocessor.Error;

// NOTE: `tokens` are what follows `#pragma` or was written in `_Pragma`, already carrying their location.
pub fn run(pp: *Preprocessor, tokens: []const Token) Error!void {
    if (tokens.len == 0) return;
    const first = tokens[0].text;
    if (std.mem.eql(u8, first, "once")) {
        pp.includes.items[pp.includes.items.len - 1].file.once = true;
        return;
    }
    if (tokens.len == 4 and std.mem.eql(u8, first, "push_macro")) return pushMacro(pp, tokens[2]);
    if (tokens.len == 4 and std.mem.eql(u8, first, "pop_macro")) return popMacro(pp, tokens[2]);
    if (std.mem.eql(u8, first, "message")) {
        try message(pp, tokens);
        return pp.addPragma(tokens);
    }
    if (tokens.len > 1 and std.mem.eql(u8, first, "GCC")) {
        const second = tokens[1].text;
        if (std.mem.eql(u8, second, "poison")) return poison(pp, tokens[2..]);
        if (std.mem.eql(u8, second, "warning")) {
            const text = try operand(pp, tokens[2..]) orelse return pp.fail(tokens[1].line, "expected a string after #pragma GCC warning");
            return pp.addWarning(fileName(pp, tokens[1]), tokens[1].line, text);
        }
        if (std.mem.eql(u8, second, "error")) {
            const text = try operand(pp, tokens[2..]) orelse return pp.fail(tokens[1].line, "expected a string after #pragma GCC error");
            return pp.fail(tokens[1].line, text);
        }
    }
    try pp.addPragma(tokens);
}

pub fn isPoison(tokens: []const Token) bool {
    return tokens.len >= 2 and std.mem.eql(u8, tokens[0].text, "GCC") and std.mem.eql(u8, tokens[1].text, "poison");
}

pub fn checkPoisoned(pp: *Preprocessor, token: Token, line: u32) Error!void {
    if (token.kind != .identifier or !pp.poisoned.contains(token.id)) return;
    return pp.fail(line, try std.fmt.allocPrint(pp.arena, "attempt to use poisoned \"{s}\"", .{token.text}));
}

fn fileName(pp: *const Preprocessor, token: Token) []const u8 {
    return if (token.file < pp.file_names.items.len) pp.file_names.items[token.file] else "";
}

fn operand(pp: *Preprocessor, tokens: []const Token) Error!?[]const u8 {
    var expanded = try expand.expandList(pp, tokens);
    if (expanded.len >= 2 and expanded[0].is(.l_paren)) {
        var end: usize = 1;
        while (end < expanded.len and !expanded[end].is(.r_paren)) end += 1;
        if (end == expanded.len) return null;
        expanded = expanded[1..end];
    }
    if (expanded.len == 0) return null;

    var text: std.ArrayList(u8) = .empty;
    for (expanded) |token| {
        if (token.kind != .string) return null;
        const quote = std.mem.findScalar(u8, token.text, '"').?;
        try text.appendSlice(pp.arena, token.text[quote + 1 .. token.text.len - 1]);
    }
    return text.items;
}

// NOTE: diagnostics have no note severity, so a message is reported as a warning.
fn message(pp: *Preprocessor, tokens: []const Token) Error!void {
    const name = fileName(pp, tokens[0]);
    const text = try operand(pp, tokens[1..]) orelse {
        return pp.addWarning(name, tokens[0].line, "expected a string after #pragma message");
    };
    try pp.addWarning(name, tokens[0].line, try std.mem.concat(pp.arena, u8, &.{ "#pragma message: ", text }));
}

fn poison(pp: *Preprocessor, tokens: []const Token) Error!void {
    for (tokens) |token| {
        if (token.kind != .identifier) return pp.fail(token.line, "expected an identifier after #pragma GCC poison");
        if (pp.macros.get(token.id) != null and !pp.poisoned.contains(token.id)) {
            const text = try std.fmt.allocPrint(pp.arena, "poisoning existing macro \"{s}\"", .{token.text});
            try pp.addWarning(fileName(pp, token), token.line, text);
        }
        try pp.poisoned.put(pp.arena, token.id, {});
    }
}

fn macroId(pp: *Preprocessor, token: Token) Error!Id {
    if (token.kind != .string or token.text.len < 3) return pp.fail(token.line, "expected a macro name in quotes");
    return pp.identifiers.intern(pp.gpa, token.text[1 .. token.text.len - 1]);
}

fn pushMacro(pp: *Preprocessor, token: Token) Error!void {
    const id = try macroId(pp, token);
    try pp.saved_macros.append(pp.arena, .{ .id = id, .macro = try pp.lookupMacro(id) });
}

fn popMacro(pp: *Preprocessor, token: Token) Error!void {
    const id = try macroId(pp, token);
    var index = pp.saved_macros.items.len;
    while (index > 0) {
        index -= 1;
        if (pp.saved_macros.items[index].id != id) continue;
        const restored = pp.saved_macros.orderedRemove(index).macro;
        try pp.writeMacro(id, restored);
        return;
    }
}
