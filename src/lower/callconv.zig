const std = @import("std");
const builtin = @import("builtin");
const c = @import("ingot");
const pp = @import("../pp/preprocessor.zig");
const Token = @import("../pp/token.zig").Token;

pub const Target = enum {
    x86_64,
    aarch64,
    riscv64,

    pub fn parse(text: []const u8) ?Target {
        if (std.mem.eql(u8, text, "x86_64")) return .x86_64;
        if (std.mem.eql(u8, text, "aarch64")) return .aarch64;
        if (std.mem.eql(u8, text, "riscv64")) return .riscv64;
        return null;
    }

    pub fn name(self: Target) []const u8 {
        return @tagName(self);
    }

    fn cValue(self: Target) c.ig_target_arch {
        return switch (self) {
            .x86_64 => @intCast(c.IG_TARGET_X86_64),
            .aarch64 => @intCast(c.IG_TARGET_AARCH64),
            .riscv64 => @intCast(c.IG_TARGET_RISCV64),
        };
    }
};

pub fn hostTarget() ?Target {
    return switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .riscv64 => .riscv64,
        else => null,
    };
}

pub const RegisterClass = enum { gpr, fpr };

pub const RegisterId = struct {
    class: RegisterClass,
    index: u8,
};

pub fn registerId(target: Target, name: []const u8) ?RegisterId {
    if (name.len == 0) return null;
    switch (target) {
        .x86_64 => {
            if (std.mem.startsWith(u8, name, "xmm")) {
                if (name.len <= 3) return null;
                const index = std.fmt.parseInt(u8, name[3..], 10) catch return null;
                if (index > 15) return null;
                return .{ .class = .fpr, .index = index };
            }
            const gprs = [_][]const u8{
                "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
                "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15",
            };
            for (gprs, 0..) |reg, index| {
                if (std.mem.eql(u8, name, reg)) return .{ .class = .gpr, .index = @intCast(index) };
            }
            return null;
        },
        .aarch64 => {
            if (name.len < 2 or name.len > 3) return null;
            const index = std.fmt.parseInt(u8, name[1..], 10) catch return null;
            return switch (name[0]) {
                'x' => if (index <= 30) .{ .class = .gpr, .index = index } else null,
                'v', 's', 'd' => if (index <= 31) .{ .class = .fpr, .index = index } else null,
                else => null,
            };
        },
        .riscv64 => {
            if (name.len >= 2 and name[0] == 'x') {
                const index = parseRiscvNumber(name[1..]) orelse return null;
                return .{ .class = .gpr, .index = index };
            }
            if (name.len >= 2 and name[0] == 'f') {
                if (parseRiscvNumber(name[1..])) |index| return .{ .class = .fpr, .index = index };
            }
            const gprs = [_]struct { []const u8, u8 }{
                .{ "zero", 0 }, .{ "ra", 1 },  .{ "sp", 2 },   .{ "gp", 3 },   .{ "tp", 4 },
                .{ "t0", 5 },   .{ "t1", 6 },  .{ "t2", 7 },   .{ "s0", 8 },   .{ "fp", 8 },
                .{ "s1", 9 },   .{ "a0", 10 }, .{ "a1", 11 },  .{ "a2", 12 },  .{ "a3", 13 },
                .{ "a4", 14 },  .{ "a5", 15 }, .{ "a6", 16 },  .{ "a7", 17 },  .{ "s2", 18 },
                .{ "s3", 19 },  .{ "s4", 20 }, .{ "s5", 21 },  .{ "s6", 22 },  .{ "s7", 23 },
                .{ "s8", 24 },  .{ "s9", 25 }, .{ "s10", 26 }, .{ "s11", 27 }, .{ "t3", 28 },
                .{ "t4", 29 },  .{ "t5", 30 }, .{ "t6", 31 },
            };
            for (gprs) |entry| {
                if (std.mem.eql(u8, name, entry[0])) return .{ .class = .gpr, .index = entry[1] };
            }
            const fprs = [_]struct { []const u8, u8 }{
                .{ "ft0", 0 },   .{ "ft1", 1 },   .{ "ft2", 2 },   .{ "ft3", 3 },  .{ "ft4", 4 },
                .{ "ft5", 5 },   .{ "ft6", 6 },   .{ "ft7", 7 },   .{ "fs0", 8 },  .{ "fs1", 9 },
                .{ "fa0", 10 },  .{ "fa1", 11 },  .{ "fa2", 12 },  .{ "fa3", 13 }, .{ "fa4", 14 },
                .{ "fa5", 15 },  .{ "fa6", 16 },  .{ "fa7", 17 },  .{ "fs2", 18 }, .{ "fs3", 19 },
                .{ "fs4", 20 },  .{ "fs5", 21 },  .{ "fs6", 22 },  .{ "fs7", 23 }, .{ "fs8", 24 },
                .{ "fs9", 25 },  .{ "fs10", 26 }, .{ "fs11", 27 }, .{ "ft8", 28 }, .{ "ft9", 29 },
                .{ "ft10", 30 }, .{ "ft11", 31 },
            };
            for (fprs) |entry| {
                if (std.mem.eql(u8, name, entry[0])) return .{ .class = .fpr, .index = entry[1] };
            }
            return null;
        },
    }
}

fn parseRiscvNumber(digits: []const u8) ?u8 {
    if (digits.len == 0 or digits.len > 2) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const index = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (index > 31) return null;
    return index;
}

pub fn registerClass(target: Target, name: []const u8) ?RegisterClass {
    return (registerId(target, name) orelse return null).class;
}

pub fn hasReturnRegister(definition: *const Definition, class: RegisterClass) bool {
    for (definition.returns) |name| {
        const found = registerId(definition.target, name) orelse continue;
        if (found.class == class) return true;
    }
    return false;
}

pub fn firstReturnRegister(definition: *const Definition, class: RegisterClass) ?RegisterId {
    for (definition.returns) |name| {
        const found = registerId(definition.target, name) orelse continue;
        if (found.class == class) return found;
    }
    return null;
}

pub fn cReturnRegister(target: Target, class: RegisterClass) RegisterId {
    return switch (target) {
        .x86_64 => .{ .class = class, .index = 0 },
        .aarch64 => .{ .class = class, .index = 0 },
        .riscv64 => .{ .class = class, .index = 10 },
    };
}

pub fn listsOverlap(target: Target, left: []const []const u8, right: []const []const u8) bool {
    for (left) |a| {
        const first = registerId(target, a) orelse continue;
        for (right) |b| {
            const second = registerId(target, b) orelse continue;
            if (first.class == second.class and first.index == second.index) return true;
        }
    }
    return false;
}

const x86_c_preserved = [_][]const u8{ "rbx", "rbp", "r12", "r13", "r14", "r15" };
const aarch64_c_preserved = [_][]const u8{
    "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28",
    "v8",  "v9",  "v10", "v11", "v12", "v13", "v14", "v15",
};
const riscv_c_preserved = [_][]const u8{
    "s1",   "s2",  "s3",  "s4",  "s5",  "s6",  "s7",  "s8",  "s9",  "s10", "s11",
    "fs0",  "fs1", "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10",
    "fs11",
};

pub fn cPreserved(target: Target) []const []const u8 {
    return switch (target) {
        .x86_64 => &x86_c_preserved,
        .aarch64 => &aarch64_c_preserved,
        .riscv64 => &riscv_c_preserved,
    };
}

const x86_preserve_most = [_][]const u8{
    "rbx", "r12", "r13", "r14", "r15", "rcx", "rsi", "rdi",
    "r8",  "r9",  "r10", "rdx",
};
const aarch64_preserve_most = [_][]const u8{
    "x9",  "x10", "x11", "x12", "x13", "x14", "x15", "x19", "x20", "x21",
    "x22", "x23", "x24", "x25", "x26", "x27", "x28", "d8",  "d9",  "d10",
    "d11", "d12", "d13", "d14", "d15",
};
const riscv_preserve_most = [_][]const u8{
    "s1",  "s2",  "s3",  "s4",   "s5",   "s6",  "s7",  "s8",  "s9",  "s10", "s11",
    "t3",  "t4",  "t5",  "t6",   "fs0",  "fs1", "fs2", "fs3", "fs4", "fs5", "fs6",
    "fs7", "fs8", "fs9", "fs10", "fs11",
};

pub fn preserveMostPreserved(target: Target) []const []const u8 {
    return switch (target) {
        .x86_64 => &x86_preserve_most,
        .aarch64 => &aarch64_preserve_most,
        .riscv64 => &riscv_preserve_most,
    };
}

pub const Definition = struct {
    name: []const u8,
    target: Target,
    args: []const []const u8 = &.{},
    fp_args: []const []const u8 = &.{},
    returns: []const []const u8 = &.{},
    preserved: []const []const u8 = &.{},
    stack_align: u32 = 16,
    red_zone: bool = false,
    line: u32 = 0,
    file: u16 = 0,
};

pub const Diagnostic = struct {
    file: u16 = 0,
    line: u32 = 0,
    message: []const u8 = "",
};

pub fn find(definitions: []const Definition, name: []const u8, target: Target) ?*const Definition {
    for (definitions) |*definition| {
        if (definition.target != target) continue;
        if (std.mem.eql(u8, definition.name, name)) return definition;
    }
    return null;
}

pub fn parsePragmas(
    arena: std.mem.Allocator,
    pragmas: []const pp.Pragma,
    out: *std.ArrayList(Definition),
) error{OutOfMemory}!?Diagnostic {
    for (pragmas) |pragma| {
        const tokens = pragma.tokens;
        if (tokens.len == 0 or !std.mem.eql(u8, tokens[0].text, "ingot")) continue;
        if (tokens.len < 2 or !std.mem.eql(u8, tokens[1].text, "callconv")) {
            return .{ .file = tokens[0].file, .line = tokens[0].line, .message = "unsupported ingot pragma" };
        }
        var parser = Parser{ .arena = arena, .tokens = tokens, .at = 2 };
        const definition = parser.parse() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return parser.diagnostic,
        };
        var duplicate = false;
        for (out.items) |existing| {
            if (existing.target != definition.target or !std.mem.eql(u8, existing.name, definition.name)) continue;
            if (!sameDefinition(existing, definition)) {
                return .{
                    .file = definition.file,
                    .line = definition.line,
                    .message = try std.fmt.allocPrint(
                        arena,
                        "conflicting redefinition of callconv {s} for {s}",
                        .{ definition.name, definition.target.name() },
                    ),
                };
            }
            duplicate = true;
            break;
        }
        if (!duplicate) try out.append(arena, definition);
    }
    return null;
}

fn sameDefinition(a: Definition, b: Definition) bool {
    if (a.stack_align != b.stack_align or a.red_zone != b.red_zone) return false;
    return sameList(a.args, b.args) and sameList(a.fp_args, b.fp_args) and
        sameList(a.returns, b.returns) and sameList(a.preserved, b.preserved);
}

fn sameList(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

const ParseError = error{ Invalid, OutOfMemory };

const Parser = struct {
    arena: std.mem.Allocator,
    tokens: []const Token,
    at: usize,
    diagnostic: Diagnostic = .{},

    fn current(self: *const Parser) Token {
        return if (self.at < self.tokens.len) self.tokens[self.at] else self.tokens[self.tokens.len - 1];
    }

    fn fail(self: *Parser, message: []const u8) ParseError {
        const token = self.current();
        self.diagnostic = .{ .file = token.file, .line = token.line, .message = message };
        return error.Invalid;
    }

    fn failFmt(self: *Parser, comptime fmt: []const u8, args: anytype) ParseError {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch return error.OutOfMemory;
        return self.fail(message);
    }

    fn identifier(self: *Parser, what: []const u8) ParseError!Token {
        if (self.at >= self.tokens.len) return self.failFmt("expected {s} in callconv pragma", .{what});
        const token = self.tokens[self.at];
        if (token.kind != .identifier) return self.failFmt("expected {s} in callconv pragma", .{what});
        self.at += 1;
        return token;
    }

    fn punctuator(self: *Parser, value: @import("../lex/token.zig").Punctuator, what: []const u8) ParseError!void {
        if (self.at >= self.tokens.len or !self.tokens[self.at].is(value)) {
            return self.failFmt("expected {s} in callconv pragma", .{what});
        }
        self.at += 1;
    }

    fn accept(self: *Parser, value: @import("../lex/token.zig").Punctuator) bool {
        if (self.at < self.tokens.len and self.tokens[self.at].is(value)) {
            self.at += 1;
            return true;
        }
        return false;
    }

    fn parse(self: *Parser) ParseError!Definition {
        const name_token = try self.identifier("a convention name");
        const reserved = [_][]const u8{
            "c", "fast", "cold", "preserve_most", "preserve_none", "win64", "custom",
        };
        for (reserved) |built_in| {
            if (std.mem.eql(u8, name_token.text, built_in)) {
                return self.fail("callconv name is reserved");
            }
        }
        const target_token = try self.identifier("a target architecture");
        const target = Target.parse(target_token.text) orelse
            return self.fail("unknown callconv target architecture");
        var definition = Definition{
            .name = name_token.text,
            .target = target,
            .line = name_token.line,
            .file = name_token.file,
        };
        var args: ?[]const []const u8 = null;
        var fp_args: ?[]const []const u8 = null;
        var returns: ?[]const []const u8 = null;
        var preserved: ?[]const []const u8 = null;
        var stack_align: ?u32 = null;
        var red_zone: ?bool = null;
        while (self.at < self.tokens.len) {
            const field = try self.identifier("a callconv option");
            if (std.mem.eql(u8, field.text, "args")) {
                if (args != null) return self.fail("duplicate args option in callconv pragma");
                args = try self.registerList(false);
            } else if (std.mem.eql(u8, field.text, "fp_args")) {
                if (fp_args != null) return self.fail("duplicate fp_args option in callconv pragma");
                fp_args = try self.registerList(false);
            } else if (std.mem.eql(u8, field.text, "returns")) {
                if (returns != null) return self.fail("duplicate returns option in callconv pragma");
                returns = try self.registerList(false);
            } else if (std.mem.eql(u8, field.text, "preserved")) {
                if (preserved != null) return self.fail("duplicate preserved option in callconv pragma");
                preserved = try self.registerList(true);
            } else if (std.mem.eql(u8, field.text, "stack")) {
                if (stack_align != null) return self.fail("duplicate stack option in callconv pragma");
                const parsed = try self.stackOption();
                stack_align = parsed.alignment;
                red_zone = parsed.red_zone;
            } else {
                return self.failFmt("unsupported callconv option {s}", .{field.text});
            }
        }
        definition.args = args orelse &.{};
        definition.fp_args = fp_args orelse &.{};
        definition.returns = returns orelse &.{};
        definition.preserved = preserved orelse &.{};
        if (stack_align) |value| definition.stack_align = value;
        if (red_zone) |value| definition.red_zone = value;
        return definition;
    }

    fn registerList(self: *Parser, allow_none: bool) ParseError![]const []const u8 {
        try self.punctuator(.l_paren, "( after callconv option");
        if (allow_none and self.at < self.tokens.len and
            self.tokens[self.at].kind == .identifier and
            std.mem.eql(u8, self.tokens[self.at].text, "none"))
        {
            self.at += 1;
            try self.punctuator(.r_paren, ") after preserved(none)");
            return &.{};
        }
        var list: std.ArrayList([]const u8) = .empty;
        if (self.accept(.r_paren)) return &.{};
        while (true) {
            const register = try self.identifier("a register name");
            try list.append(self.arena, register.text);
            if (self.accept(.comma)) continue;
            try self.punctuator(.r_paren, ") after register list");
            break;
        }
        return list.items;
    }

    fn stackOption(self: *Parser) ParseError!struct { alignment: u32, red_zone: bool } {
        try self.punctuator(.l_paren, "( after stack");
        const align_token = try self.identifier("align");
        if (!std.mem.eql(u8, align_token.text, "align")) return self.fail("expected align in stack option");
        if (self.at >= self.tokens.len or self.tokens[self.at].kind != .number) {
            return self.fail("expected stack alignment number");
        }
        const number = self.tokens[self.at];
        self.at += 1;
        const alignment = std.fmt.parseInt(u32, number.text, 0) catch return self.fail("invalid stack alignment");
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment) or alignment > 4096) {
            return self.fail("stack alignment must be a power of two up to 4096");
        }
        var red_zone = false;
        if (self.accept(.comma)) {
            const option = try self.identifier("red zone option");
            if (std.mem.eql(u8, option.text, "red_zone")) {
                red_zone = true;
            } else if (std.mem.eql(u8, option.text, "no_red_zone")) {
                red_zone = false;
            } else {
                return self.fail("expected red_zone or no_red_zone in stack option");
            }
        }
        try self.punctuator(.r_paren, ") after stack option");
        return .{ .alignment = alignment, .red_zone = red_zone };
    }
};

pub fn registerModule(
    arena: std.mem.Allocator,
    module: *c.ig_module,
    definitions: []const Definition,
) error{OutOfMemory}!?Diagnostic {
    for (definitions) |definition| {
        if (listsOverlap(definition.target, definition.preserved, definition.returns)) {
            return .{
                .file = definition.file,
                .line = definition.line,
                .message = try std.fmt.allocPrint(
                    arena,
                    "callconv {s} preserves one of its return registers",
                    .{definition.name},
                ),
            };
        }
        const name = try arena.dupeSentinel(u8, definition.name, 0);
        const args = try cStringList(arena, definition.args);
        const fp_args = try cStringList(arena, definition.fp_args);
        const returns = try cStringList(arena, definition.returns);
        const preserved = try cStringList(arena, definition.preserved);
        const desc = c.ig_callconv_desc{
            .name = name.ptr,
            .target = definition.target.cValue(),
            .args = if (args.len == 0) null else args.ptr,
            .arg_count = args.len,
            .fp_args = if (fp_args.len == 0) null else fp_args.ptr,
            .fp_arg_count = fp_args.len,
            .returns = if (returns.len == 0) null else returns.ptr,
            .return_count = returns.len,
            .preserved = if (preserved.len == 0) null else preserved.ptr,
            .preserved_count = preserved.len,
            .stack_align = definition.stack_align,
            .red_zone = @intFromBool(definition.red_zone),
        };
        if (c.ig_module_add_callconv(module, &desc) != c.IG_OK) {
            return .{
                .file = definition.file,
                .line = definition.line,
                .message = try std.fmt.allocPrint(
                    arena,
                    "invalid callconv {s} for {s}",
                    .{ definition.name, definition.target.name() },
                ),
            };
        }
    }
    return null;
}

fn cStringList(arena: std.mem.Allocator, list: []const []const u8) error{OutOfMemory}![]const [*c]const u8 {
    if (list.len == 0) return &.{};
    const result = try arena.alloc([*c]const u8, list.len);
    for (list, result) |item, *slot| {
        const bytes = try arena.dupeSentinel(u8, item, 0);
        slot.* = bytes.ptr;
    }
    return result;
}
