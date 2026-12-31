const std = @import("std");
const Preprocessor = @import("preprocessor.zig").Preprocessor;
const Token = @import("token.zig").Token;

// NOTE: the bits of `IG_FEATURE_*`, with each feature's implied ones set.
pub const avx2: u32 = 1 | ssse3 | sse41;
pub const ssse3: u32 = 2;
pub const sse41: u32 = 4 | ssse3;

pub const Request = struct {
    features: u32 = 0,
    // NOTE: something no code is generated for, so a function asking for it cannot be compiled.
    beyond_avx2: bool = false,
};

const avx2_names = [_][]const u8{
    "avx",            "avx2",           "arch=x86-64-v3", "arch=haswell",
    "arch=broadwell", "arch=skylake",   "arch=znver1",    "arch=znver2",
    "arch=znver3",    "arch=alderlake",
};

const sse41_names = [_][]const u8{
    "sse4",         "sse4.1",        "sse4.2",           "arch=x86-64-v2",
    "arch=nehalem", "arch=westmere", "arch=sandybridge", "arch=ivybridge",
};

fn isOneOf(part: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, part, name)) return true;
    }
    return false;
}

// NOTE: other extensions only let the compiler pick other instructions, so they can be left unused.
pub fn request(text: []const u8) Request {
    var found: Request = .{};
    var parts = std.mem.tokenizeAny(u8, text, "\", ");
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, "avx512") or std.mem.eql(u8, part, "arch=x86-64-v4")) {
            found.beyond_avx2 = true;
        } else if (isOneOf(part, &avx2_names)) {
            found.features |= avx2;
        } else if (isOneOf(part, &sse41_names)) {
            found.features |= sse41;
        } else if (std.mem.eql(u8, part, "ssse3")) {
            found.features |= ssse3;
        }
    }
    return found;
}

// NOTE: from the token at `position` on, functions may also use these.
pub const Change = struct {
    position: u64,
    features: u32,
};

// NOTE: follows `#pragma GCC target`, `push_options`, `pop_options` and `reset_options`.
// Returns the pragma it cannot make sense of.
pub fn collect(arena: std.mem.Allocator, pp: *const Preprocessor, out: *std.ArrayList(Change)) !?Token {
    var stack: std.ArrayList(u32) = .empty;
    var current: u32 = 0;

    for (pp.pragmas.items) |pragma| {
        const tokens = pragma.tokens;
        if (tokens.len < 2 or !std.mem.eql(u8, tokens[0].text, "GCC")) continue;
        const directive = tokens[1].text;

        if (std.mem.eql(u8, directive, "push_options")) {
            try stack.append(arena, current);
            continue;
        }
        if (std.mem.eql(u8, directive, "pop_options")) {
            current = stack.pop() orelse return tokens[1];
        } else if (std.mem.eql(u8, directive, "reset_options")) {
            current = 0;
        } else if (std.mem.eql(u8, directive, "target")) {
            for (tokens[2..]) |token| {
                if (token.kind == .string) current |= request(token.text).features;
            }
        } else continue;

        try out.append(arena, .{ .position = pragma.position, .features = current });
    }

    return null;
}
