const std = @import("std");
const Token = @import("../pp/token.zig").Token;
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const value_of = @import("attribute_value.zig");

const Parser = parser.Parser;
const Error = parser.Error;

// TODO: keep attributes and `__extension__` in the tree once semantic analysis reads them.
pub fn skip(self: *Parser) Error!void {
    while (true) {
        if (self.acceptKeyword(.__extension__)) continue;
        if (self.acceptKeyword(.__attribute__)) {
            const from = self.at;
            try self.skipParentheses();
            try gnuAttributes(self, from);
            continue;
        }
        if (self.is(.l_bracket) and self.peek(1).is(.l_bracket)) {
            try bracketAttributes(self);
            continue;
        }
        return;
    }
}

fn bracketAttributes(self: *Parser) Error!void {
    self.at += 2;
    while (true) {
        if (self.is(.r_bracket) and self.peek(1).is(.r_bracket)) {
            self.at += 2;
            return;
        }
        const first = self.peek(0);
        if (first.kind == .identifier and
            (std.mem.eql(u8, first.text, "ingot") or std.mem.eql(u8, first.text, "clang") or
                std.mem.eql(u8, first.text, "gnu")))
        {
            if (!self.peek(1).is(.colon_colon)) return self.fail("expected :: in attribute namespace");
            const name = self.peek(2);
            if (name.kind != .identifier) return self.fail("expected an attribute name");
            self.at += 3;
            if (std.mem.eql(u8, name.text, "bounds") and std.mem.eql(u8, first.text, "ingot")) {
                try self.expect(.l_paren, "expected ( after ingot::bounds");
                const argument = self.peek(0);
                if (argument.kind != .number) return self.fail("expected a positive integer in ingot::bounds");
                const count = std.fmt.parseInt(u32, argument.text, 0) catch
                    return self.fail("invalid ingot::bounds argument");
                if (count == 0) return self.fail("ingot::bounds must be positive");
                self.at += 1;
                try self.expect(.r_paren, "expected ) after ingot::bounds argument");
                try pushNote(self, .{ .bounds = count });
            } else if (std.mem.eql(u8, name.text, "tail") and std.mem.eql(u8, first.text, "ingot")) {
                try pushNote(self, .{ .tail = true });
            } else if (std.mem.eql(u8, name.text, "musttail") and std.mem.eql(u8, first.text, "clang")) {
                try pushNote(self, .{ .tail = true });
            } else if (std.mem.eql(u8, name.text, "preserve_none")) {
                try pushNote(self, .{ .preserve_none = true });
            } else if (std.mem.eql(u8, name.text, "preserve_most")) {
                try pushNote(self, .{ .preserve_most = true });
            } else if (std.mem.eql(u8, name.text, "callconv") and
                std.mem.eql(u8, first.text, "ingot"))
            {
                try self.expect(.l_paren, "expected ( after ingot::callconv");
                const argument = self.peek(0);
                if (argument.kind != .identifier) {
                    return self.fail("expected a calling convention name in ingot::callconv");
                }
                const name_index: u32 = @intCast(self.at);
                self.at += 1;
                try self.expect(.r_paren, "expected ) after ingot::callconv name");
                try pushNote(self, .{ .convention = name_index });
            } else if (std.mem.eql(u8, name.text, "secret") and
                std.mem.eql(u8, first.text, "ingot"))
            {
                try pushNote(self, .{ .secret = true });
            } else if ((std.mem.eql(u8, name.text, "gc") or
                std.mem.eql(u8, name.text, "gc_strategy")) and std.mem.eql(u8, first.text, "ingot"))
            {
                try self.expect(.l_paren, "expected ( after ingot::gc");
                const argument = self.peek(0);
                const gc_index: u32 = @intCast(self.at);
                if (argument.kind == .identifier) {
                    self.at += 1;
                } else if (argument.kind == .string and argument.text.len >= 2) {
                    if (argument.text[1 .. argument.text.len - 1].len == 0) {
                        return self.fail("expected a GC strategy name in ingot::gc");
                    }
                    self.at += 1;
                } else {
                    return self.fail("expected a GC strategy name in ingot::gc");
                }
                try self.expect(.r_paren, "expected ) after ingot::gc name");
                try pushNote(self, .{ .gc = gc_index });
            } else if (std.mem.eql(u8, name.text, "gc_ref") and
                std.mem.eql(u8, first.text, "ingot"))
            {
                try pushNote(self, .{ .gc_ref = true });
            } else if (std.mem.eql(u8, first.text, "ingot")) {
                return self.fail("unsupported ingot attribute");
            }
        } else {
            try skipAttributeEntry(self);
        }
        if (self.accept(.comma)) continue;
        if (self.is(.r_bracket) and self.peek(1).is(.r_bracket)) continue;
        return self.fail("expected , or ]] in attribute list");
    }
}

fn skipAttributeEntry(self: *Parser) Error!void {
    var parentheses: u32 = 0;
    while (self.at < self.tokens.len) {
        if (self.is(.l_paren)) {
            parentheses += 1;
        } else if (self.is(.r_paren)) {
            if (parentheses == 0) return self.fail("unbalanced attribute");
            parentheses -= 1;
        } else if (parentheses == 0 and self.is(.comma)) {
            return;
        } else if (parentheses == 0 and self.is(.r_bracket) and self.peek(1).is(.r_bracket)) {
            return;
        }
        self.at += 1;
    }
    return self.fail("unterminated attribute");
}

// NOTE: attributes that would give a different program if ignored. The rest are hints.
fn changesMeaning(name: []const u8) bool {
    const names = [_][]const u8{
        "scalar_storage_order", "ifunc",
        "ms_abi",               "weakref",
        "naked",                "regparm",
        "ms_struct",            "gcc_struct",
    };
    for (names) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

const TargetRequest = enum { baseline, avx2, beyond_avx2 };

fn asksFor(text: []const u8, wanted: []const []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, text, "\", ");
    while (parts.next()) |part| {
        for (wanted) |name| {
            if (std.mem.eql(u8, part, name)) return true;
        }
    }
    return false;
}

const sse41_targets = [_][]const u8{
    "sse4",         "sse4.1",        "sse4.2",           "arch=x86-64-v2",
    "arch=nehalem", "arch=westmere", "arch=sandybridge", "arch=ivybridge",
};

// NOTE: other extensions only let the compiler pick other instructions, so they can be left unused.
fn targetRequest(text: []const u8) TargetRequest {
    const avx2 = [_][]const u8{
        "avx",            "avx2",           "arch=x86-64-v3", "arch=haswell",
        "arch=broadwell", "arch=skylake",   "arch=znver1",    "arch=znver2",
        "arch=znver3",    "arch=alderlake",
    };
    var result = TargetRequest.baseline;
    var parts = std.mem.tokenizeAny(u8, text, "\", ");
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, "avx512") or std.mem.eql(u8, part, "arch=x86-64-v4")) return .beyond_avx2;
        for (avx2) |name| {
            if (std.mem.eql(u8, part, name)) result = .avx2;
        }
    }
    return result;
}

fn gnuAttributes(self: *Parser, from: u32) Error!void {
    for (from..self.at) |index| {
        const token = self.tokens[index];
        if (token.kind != .identifier) continue;
        const name = std.mem.trim(u8, token.text, "_");
        const argument: ?Token = if (index + 2 < self.at and self.tokens[index + 1].is(.l_paren)) self.tokens[index + 2] else null;
        var note = ast.Note{};
        if (std.mem.eql(u8, name, "transparent_union")) {
            note.transparent = true;
        } else if (std.mem.eql(u8, name, "weak")) {
            note.weak = true;
        } else if (std.mem.eql(u8, name, "common")) {
            note.common = true;
        } else if (std.mem.eql(u8, name, "gnu_inline")) {
            note.gnu_inline = true;
        } else if (std.mem.eql(u8, name, "always_inline")) {
            note.always_inline = true;
        } else if (std.mem.eql(u8, name, "used")) {
            note.used = true;
        } else if (std.mem.eql(u8, name, "noinline")) {
            note.no_inline = true;
        } else if (std.mem.eql(u8, name, "visibility")) {
            const value = argument orelse return self.fail("visibility requires a string argument");
            if (value.kind != .string or value.text.len < 2) {
                return self.fail("visibility requires a string argument");
            }
            const spelling = value.text[1 .. value.text.len - 1];
            if (std.mem.eql(u8, spelling, "default")) {
                note.visibility = .default;
            } else if (std.mem.eql(u8, spelling, "hidden") or std.mem.eql(u8, spelling, "internal")) {
                // NOTE: `internal` only promises more than `hidden`, so hidden is a correct reading of it.
                note.visibility = .hidden;
            } else if (std.mem.eql(u8, spelling, "protected")) {
                note.visibility = .protected;
            } else {
                return self.fail("unsupported visibility; expected default, hidden, internal or protected");
            }
        } else if (std.mem.eql(u8, name, "constructor") or std.mem.eql(u8, name, "destructor")) {
            var priority: u16 = ast.default_priority;
            if (argument) |found| {
                priority = std.fmt.parseInt(u16, found.text, 0) catch
                    return self.fail("a priority must be an integer from 0 to 65535");
            }
            if (std.mem.eql(u8, name, "constructor")) {
                note.constructor = priority;
            } else {
                note.destructor = priority;
            }
        } else if (std.mem.eql(u8, name, "section")) {
            const value = argument orelse return self.fail("section requires a string argument");
            if (value.kind != .string) return self.fail("section requires a string argument");
            note.section = @intCast(index + 2);
        } else if (std.mem.eql(u8, name, "alias")) {
            const value = argument orelse return self.fail("alias requires a string argument");
            if (value.kind != .string) return self.fail("alias requires a string argument");
            note.alias = @intCast(index + 2);
        } else if (std.mem.eql(u8, name, "cleanup")) {
            const value = argument orelse return self.fail("cleanup requires a function name");
            if (value.kind != .identifier) return self.fail("cleanup requires a function name");
            note.cleanup = @intCast(index + 2);
        } else if (std.mem.eql(u8, name, "musttail") or std.mem.eql(u8, name, "tail")) {
            note.tail = true;
        } else if (std.mem.eql(u8, name, "preserve_none")) {
            note.preserve_none = true;
        } else if (std.mem.eql(u8, name, "preserve_most")) {
            note.preserve_most = true;
        } else if (std.mem.eql(u8, name, "packed")) {
            note.packed_layout = true;
        } else if (std.mem.eql(u8, name, "may_alias")) {
            note.may_alias = true;
        } else if (std.mem.eql(u8, name, "aligned")) {
            note.alignment = 16;
            if (argument) |found| {
                // NOTE: `__alignof__` of a type asks for no more than a member of it already has.
                const natural = std.mem.startsWith(u8, std.mem.trim(u8, found.text, "_"), "alignof");
                note.alignment = value_of.evaluate(enclosed(self, index + 1)) orelse 0;
                note.unsupported = note.alignment == 0 and !natural;
            }
        } else if (std.mem.eql(u8, name, "vector_size")) {
            if (argument == null) return self.fail("vector_size requires a size");
            note.vector_size = value_of.evaluate(enclosed(self, index + 1)) orelse 0;
            note.unsupported = note.vector_size == 0;
        } else if (std.mem.eql(u8, name, "mode")) {
            const mode = std.mem.trim(u8, (argument orelse continue).text, "_");
            const modes = [_]struct { []const u8, u16 }{
                .{ "QI", 8 }, .{ "byte", 8 }, .{ "HI", 16 }, .{ "SI", 32 }, .{ "DI", 64 }, .{ "word", 64 }, .{ "pointer", 64 },
            };
            note.unsupported = true;
            for (modes) |entry| {
                if (!std.mem.eql(u8, mode, entry[0])) continue;
                note.mode = entry[1];
                note.unsupported = false;
            }
        } else if (std.mem.eql(u8, name, "target")) {
            for (self.tokens[index + 1 .. self.at]) |value| {
                if (value.is(.r_paren)) break;
                if (value.kind != .string) continue;
                const wanted = targetRequest(value.text);
                note.unsupported = note.unsupported or wanted == .beyond_avx2;
                note.needs_avx2 = note.needs_avx2 or wanted == .avx2;
                note.needs_ssse3 = note.needs_ssse3 or asksFor(value.text, &.{"ssse3"});
                note.needs_sse41 = note.needs_sse41 or asksFor(value.text, &sse41_targets);
            }
        } else if (changesMeaning(name)) {
            note.unsupported = true;
        } else continue;
        try pushNote(self, note);
    }
}

// NOTE: what stands between the parenthesis at `open` and the one that closes it.
fn enclosed(self: *const Parser, open: usize) []const Token {
    var depth: u32 = 0;
    for (self.tokens[open..self.at], open..) |token, index| {
        if (token.is(.l_paren)) depth += 1;
        if (!token.is(.r_paren)) continue;
        depth -= 1;
        if (depth == 0) return self.tokens[open + 1 .. index];
    }
    return &.{};
}

fn conventionName(self: *const Parser, note: ast.Note) ?[]const u8 {
    if (note.preserve_none) return "preserve_none";
    if (note.preserve_most) return "preserve_most";
    if (note.convention) |index| {
        if (index < self.tokens.len) return self.tokens[index].text;
    }
    return null;
}

fn gcName(self: *const Parser, note: ast.Note) ?[]const u8 {
    if (note.gc) |index| {
        if (index >= self.tokens.len) return null;
        const text = self.tokens[index].text;
        if (text.len >= 2 and text[0] == '"') return text[1 .. text.len - 1];
        return text;
    }
    return null;
}

fn pushNote(self: *Parser, note: ast.Note) Error!void {
    if (gcName(self, note)) |wanted| {
        for (self.pending.items) |existing| {
            if (gcName(self, existing)) |previous| {
                if (!std.mem.eql(u8, previous, wanted)) {
                    return self.fail("conflicting GC strategies");
                }
            }
        }
    }
    if (note.visibility) |wanted| {
        for (self.pending.items) |existing| {
            if (existing.visibility) |previous| {
                if (previous != wanted) return self.fail("conflicting visibility attributes");
            }
        }
    }
    if (conventionName(self, note)) |wanted| {
        for (self.pending.items) |existing| {
            if (conventionName(self, existing)) |previous| {
                if (std.mem.eql(u8, previous, wanted)) continue;
                if ((std.mem.eql(u8, previous, "preserve_none") and std.mem.eql(u8, wanted, "preserve_most")) or
                    (std.mem.eql(u8, previous, "preserve_most") and std.mem.eql(u8, wanted, "preserve_none")))
                {
                    return self.fail("conflicting preserve_none and preserve_most attributes");
                }
                return self.fail("conflicting calling convention attributes");
            }
        }
    }
    try self.pending.append(self.arena, note);
}
