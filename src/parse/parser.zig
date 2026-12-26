const std = @import("std");
const Token = @import("../pp/token.zig").Token;
const lex = @import("../lex/token.zig");
const identifiers = @import("../lex/identifiers.zig");
const ast = @import("ast.zig");
const capsule = @import("capsule.zig");
const declaration = @import("declaration.zig");

const Keyword = identifiers.Keyword;
const Identifiers = identifiers.Identifiers;
const Id = identifiers.Id;

pub const Error = error{ ParseFailed, OutOfMemory };

// NOTE: keeps hostile input from overflowing the stack.
const max_depth = 2048;

// NOTE: type names GCC has built in, which headers use as if declared.
const builtin_types = [_][]const u8{
    "__builtin_va_list", "__int128_t", "__uint128_t", "__float128", "__float80", "__ibm128",
    "_Float16",          "_Float32",   "_Float64",    "_Float128",  "_Float32x", "_Float64x",
    "_Decimal32",        "_Decimal64", "_Decimal128", "__bf16",     "__fp16",
};

pub const Kind = ast.ScopeKind;

const Shadowed = struct {
    id: Id,
    kind: Kind,
};

// NOTE: which names are typedefs, indexed by identifier, with what each scope hid so it can be put back.
pub const Scopes = struct {
    kinds: std.ArrayList(Kind) = .empty,
    shadowed: std.ArrayList(Shadowed) = .empty,

    pub fn get(self: *const Scopes, id: Id) Kind {
        const index = @backingInt(id);
        return if (index < self.kinds.items.len) self.kinds.items[index] else .undeclared;
    }

    pub fn declare(self: *Scopes, arena: std.mem.Allocator, id: Id, kind: Kind) !void {
        const index = @backingInt(id);
        if (index >= self.kinds.items.len) {
            try self.kinds.appendNTimes(arena, .undeclared, index + 1 - self.kinds.items.len);
        }
        try self.shadowed.append(arena, .{ .id = id, .kind = self.kinds.items[index] });
        self.kinds.items[index] = kind;
    }

    pub fn enter(self: *const Scopes) usize {
        return self.shadowed.items.len;
    }

    pub fn leave(self: *Scopes, mark: usize) void {
        while (self.shadowed.items.len > mark) {
            const entry = self.shadowed.pop().?;
            self.kinds.items[@backingInt(entry.id)] = entry.kind;
        }
    }
};

pub const Diagnostic = struct {
    file: u16 = 0,
    line: u32 = 0,
    message: []const u8 = "",
    near: []const u8 = "",
};

pub const Parser = struct {
    // NOTE: holds the tree and the scopes, and is freed only as a whole.
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    names: *Identifiers,
    tokens: []const Token,
    at: u32 = 0,
    tree: ast.Ast = .{},
    scopes: Scopes = .{},
    depth: u32 = 0,
    pending: std.ArrayList(ast.Note) = .empty,
    diagnostic: Diagnostic = .{},
    capture: ?*capsule.Recorder = null,
    capsule_cache: ?*capsule.Cache = null,
    capsule_skip_file: ?u16 = null,

    // NOTE: `tokens` are preprocessed, and `names` is the table their identifiers were interned in.
    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        names: *Identifiers,
        tokens: []const Token,
    ) Error!Parser {
        var self = Parser{
            .gpa = gpa,
            .arena = arena,
            .names = names,
            .tokens = tokens,
        };
        for (builtin_types) |name| {
            try self.scopes.declare(arena, try names.intern(gpa, name), .type_name);
        }
        return self;
    }

    pub fn parse(self: *Parser) Error!ast.Ast {
        try self.tree.nodes.ensureTotalCapacity(self.arena, self.tokens.len);
        while (self.at < self.tokens.len) {
            if (self.cacheEligible()) {
                {
                    var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
                    defer scratch_state.deinit();
                    const scratch = scratch_state.allocator();
                    if (try self.replayCapsule(scratch)) continue;
                    try self.parseCaptured(scratch);
                }
                continue;
            }
            try declaration.external(self);
        }
        try self.add(.translation_unit, 0, 0);
        return self.tree;
    }

    pub fn scopeKind(self: *Parser, id: Id) Kind {
        const kind = self.scopes.get(id);
        if (self.capture) |rec| rec.lookup(self.names.name(id), kind);
        return kind;
    }

    pub fn declareName(self: *Parser, id: Id, kind: Kind) Error!void {
        try self.scopes.declare(self.arena, id, kind);
        if (self.capture) |rec| try rec.declare(self.names.name(id), kind);
    }

    pub fn enterScope(self: *Parser) usize {
        const saved = self.scopes.enter();
        if (self.capture) |rec| rec.enter();
        return saved;
    }

    pub fn leaveScope(self: *Parser, saved: usize) void {
        self.scopes.leave(saved);
        if (self.capture) |rec| rec.leave();
    }

    fn cacheEligible(self: *const Parser) bool {
        if (self.capsule_cache == null or self.capture != null) return false;
        if (self.capsule_skip_file) |skip| {
            if (self.tokens[self.at].file == skip) return false;
        }
        return true;
    }

    fn replayCapsule(self: *Parser, scratch: std.mem.Allocator) Error!bool {
        const cache = self.capsule_cache orelse return false;
        const remaining = self.tokens.len - self.at;
        const count = @min(remaining, 3);
        var sigs: [3]capsule.TokenSig = undefined;
        var keys: [3]capsule.BucketKey = undefined;
        for (0..count) |index| {
            sigs[index] = capsule.tokenSig(self.tokens[self.at + index]);
            keys[index] = capsule.prefixKey(sigs[0 .. index + 1]);
        }
        const candidates = try cache.candidates(scratch, keys[0..count]);
        for (candidates) |candidate| {
            if (!self.matchesTokens(candidate.tokens)) continue;
            if (!try self.validateCapsule(candidate)) continue;
            try self.applyCapsule(candidate);
            cache.recordHit();
            return true;
        }
        return false;
    }

    fn matchesTokens(self: *const Parser, sigs: []const capsule.TokenSig) bool {
        if (self.at + sigs.len > self.tokens.len) return false;
        for (sigs, self.tokens[self.at..][0..sigs.len]) |sig, token| {
            if (sig.kind != token.kind or sig.punctuator != token.punctuator) return false;
            if (!std.mem.eql(u8, sig.text, token.text)) return false;
        }
        return true;
    }

    const OverlayChange = struct {
        id: Id,
        previous: ?ast.ScopeKind,
    };

    fn validateCapsule(self: *Parser, candidate: *const capsule.Capsule) Error!bool {
        var overlay: std.AutoHashMapUnmanaged(Id, ast.ScopeKind) = .empty;
        defer overlay.deinit(self.gpa);
        var changes: std.ArrayList(OverlayChange) = .empty;
        defer changes.deinit(self.gpa);
        var frames: std.ArrayList(usize) = .empty;
        defer frames.deinit(self.gpa);

        for (candidate.events) |event| {
            switch (event) {
                .lookup => |action| {
                    const id = try self.names.intern(self.gpa, action.name);
                    const actual = overlay.get(id) orelse self.scopes.get(id);
                    if (actual != action.kind) return false;
                },
                .declare => |action| {
                    const id = try self.names.intern(self.gpa, action.name);
                    const previous = overlay.get(id);
                    try changes.append(self.gpa, .{ .id = id, .previous = previous });
                    try overlay.put(self.gpa, id, action.kind);
                },
                .enter => try frames.append(self.gpa, changes.items.len),
                .leave => {
                    if (frames.items.len == 0) return false;
                    const saved = frames.pop().?;
                    if (saved > changes.items.len) return false;
                    while (changes.items.len > saved) {
                        const change = changes.pop().?;
                        if (change.previous) |previous| {
                            try overlay.put(self.gpa, change.id, previous);
                        } else {
                            _ = overlay.remove(change.id);
                        }
                    }
                },
            }
        }
        return frames.items.len == 0;
    }

    fn applyCapsule(self: *Parser, candidate: *const capsule.Capsule) Error!void {
        const start_token = self.at;
        const start_node = self.tree.nodes.len;
        for (candidate.nodes) |node| {
            try self.tree.nodes.append(self.arena, .{
                .tag = node.tag,
                .token = start_token + node.token,
                .size = node.size,
            });
        }
        for (candidate.notes) |saved| {
            var note = saved.note;
            if (note.symbol) |offset| note.symbol = start_token + offset;
            const node_index: u32 = @intCast(start_node + saved.node);
            try self.tree.notes.put(self.arena, node_index, note);
        }
        for (candidate.top_level) |action| {
            const id = try self.names.intern(self.gpa, action.name);
            try self.scopes.declare(self.arena, id, action.kind);
        }
        self.at = start_token + @as(u32, @intCast(candidate.tokens.len));
    }

    fn parseCaptured(self: *Parser, scratch: std.mem.Allocator) Error!void {
        const cache = self.capsule_cache orelse return declaration.external(self);
        var recorder = capsule.Recorder{ .arena = scratch };
        const previous = self.capture;
        self.capture = &recorder;
        defer self.capture = previous;

        const start_token = self.at;
        const start_node = self.tree.nodes.len;
        declaration.external(self) catch |err| return err;
        const end_token = self.at;
        const end_node = self.tree.nodes.len;
        if (end_node == start_node) return;

        cache.recordMiss();
        if (!recorder.valid or end_token <= start_token) return;
        const token_count: usize = end_token - start_token;
        if (token_count > capsule.max_tokens) return;

        const token_sigs = try scratch.alloc(capsule.TokenSig, token_count);
        for (token_sigs, self.tokens[start_token..end_token]) |*dest, token| {
            dest.* = capsule.tokenSig(token);
        }
        const node_count = end_node - start_node;
        const node_sigs = try scratch.alloc(capsule.NodeSig, node_count);
        for (node_sigs, start_node..end_node) |*dest, index| {
            const node = self.tree.nodes.get(index);
            if (node.token < start_token or node.token >= end_token) return;
            dest.* = .{
                .tag = node.tag,
                .token = node.token - start_token,
                .size = node.size,
            };
        }
        var notes: std.ArrayList(capsule.NoteSig) = .empty;
        for (start_node..end_node) |index| {
            const found = self.tree.notes.get(@intCast(index)) orelse continue;
            var note = found;
            if (note.symbol) |symbol_index| {
                if (symbol_index < start_token or symbol_index >= end_token) return;
                note.symbol = symbol_index - start_token;
            }
            try notes.append(scratch, .{ .node = @intCast(index - start_node), .note = note });
        }
        try cache.store(.{
            .tokens = token_sigs,
            .nodes = node_sigs,
            .notes = notes.items,
            .events = recorder.events.items,
            .top_level = recorder.top_level.items,
        });
    }

    pub fn mark(self: *const Parser) usize {
        return self.tree.nodes.len;
    }

    // NOTE: the nodes added since `start` become the children of this one.
    pub fn add(self: *Parser, tag: ast.Tag, token: u32, start: usize) Error!void {
        const size: u32 = @intCast(self.tree.nodes.len - start + 1);
        try self.tree.nodes.append(self.arena, .{ .tag = tag, .token = token, .size = size });
    }

    pub fn leaf(self: *Parser, tag: ast.Tag) Error!void {
        try self.add(tag, self.at, self.mark());
        self.at += 1;
    }

    pub fn peek(self: *const Parser, ahead: u32) Token {
        const index = self.at + ahead;
        return if (index < self.tokens.len) self.tokens[index] else .{ .kind = .end };
    }

    pub fn is(self: *const Parser, punctuator: lex.Punctuator) bool {
        return self.peek(0).is(punctuator);
    }

    pub fn accept(self: *Parser, punctuator: lex.Punctuator) bool {
        if (!self.is(punctuator)) return false;
        self.at += 1;
        return true;
    }

    pub fn expect(self: *Parser, punctuator: lex.Punctuator, message: []const u8) Error!void {
        if (!self.accept(punctuator)) return self.fail(message);
    }

    pub fn keyword(self: *const Parser, ahead: u32) ?Keyword {
        const token = self.peek(ahead);
        if (token.kind != .identifier) return null;
        const found = token.id.keyword() orelse return null;
        return switch (found) {
            .__alignof, .__alignof__, .alignof => ._Alignof,
            .__asm, .__asm__ => .@"asm",
            .__attribute => .__attribute__,
            .__const, .__const__ => .@"const",
            .__inline, .__inline__ => .@"inline",
            .__restrict, .__restrict__ => .restrict,
            .__signed, .__signed__ => .signed,
            .__thread, .thread_local => ._Thread_local,
            .__typeof, .__typeof__ => .typeof,
            .__volatile, .__volatile__ => .@"volatile",
            .__complex__ => ._Complex,
            .bool => ._Bool,
            .alignas => ._Alignas,
            .static_assert => ._Static_assert,
            else => found,
        };
    }

    pub fn acceptKeyword(self: *Parser, wanted: Keyword) bool {
        if (self.keyword(0) != wanted) return false;
        self.at += 1;
        return true;
    }

    pub fn identifier(self: *const Parser, ahead: u32) ?Id {
        const token = self.peek(ahead);
        if (token.kind != .identifier or token.id.keyword() != null) return null;
        return token.id;
    }

    pub fn deeper(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) return self.fail("nested too deeply");
    }

    // NOTE: passes over a parenthesized run of tokens whose contents nothing reads yet.
    pub fn skipParentheses(self: *Parser) Error!void {
        try self.expect(.l_paren, "expected (");
        var depth: u32 = 1;
        while (depth > 0) : (self.at += 1) {
            if (self.at >= self.tokens.len) return self.fail("unbalanced parentheses");
            if (self.is(.l_paren)) depth += 1;
            if (self.is(.r_paren)) depth -= 1;
        }
    }

    // TODO: keep attributes and `__extension__` in the tree once semantic analysis reads them.
    pub fn skipAttributes(self: *Parser) Error!void {
        while (true) {
            if (self.acceptKeyword(.__extension__)) continue;
            if (self.acceptKeyword(.__attribute__)) {
                const from = self.at;
                try self.skipParentheses();
                try self.attribute(from);
                continue;
            }
            if (self.is(.l_bracket) and self.peek(1).is(.l_bracket)) {
                var depth: u32 = 0;
                while (self.at < self.tokens.len) {
                    if (self.is(.l_bracket)) depth += 1;
                    if (self.is(.r_bracket)) depth -= 1;
                    self.at += 1;
                    if (depth == 0) break;
                }
                continue;
            }
            return;
        }
    }

    // NOTE: attributes that would give a different program if ignored. The rest are hints.
    fn changesMeaning(name: []const u8) bool {
        const names = [_][]const u8{
            "vector_size", "scalar_storage_order", "cleanup", "constructor",
            "destructor",  "alias",                "ifunc",   "ms_abi",
            "weakref",     "naked",                "regparm", "ms_struct",
            "gcc_struct",  "section",
        };
        for (names) |known| {
            if (std.mem.eql(u8, name, known)) return true;
        }
        return false;
    }

    fn attribute(self: *Parser, from: u32) Error!void {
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
            } else if (std.mem.eql(u8, name, "packed")) {
                note.packed_layout = true;
            } else if (std.mem.eql(u8, name, "aligned")) {
                note.alignment = 16;
                if (argument) |found| {
                    // NOTE: `__alignof__` of a type asks for no more than a member of it already has.
                    const natural = std.mem.startsWith(u8, std.mem.trim(u8, found.text, "_"), "alignof");
                    note.alignment = std.fmt.parseInt(u32, found.text, 0) catch 0;
                    note.unsupported = note.alignment == 0 and !natural;
                }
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
            } else if (changesMeaning(name)) {
                note.unsupported = true;
            } else continue;
            try self.pending.append(self.arena, note);
        }
    }

    pub fn noted(self: *const Parser) usize {
        return self.pending.items.len;
    }

    // NOTE: gives the node just added what was noted since `from`, and keeps it for siblings if `keep` is set.
    pub fn annotate(self: *Parser, from: usize, keep: bool) Error!void {
        if (from >= self.pending.items.len) return;
        const entry = try self.tree.notes.getOrPutValue(self.arena, @intCast(self.tree.nodes.len - 1), .{});
        for (self.pending.items[from..]) |note| {
            entry.value_ptr.merge(note);
        }
        if (!keep) self.pending.items.len = from;
    }

    pub fn fail(self: *Parser, message: []const u8) Error {
        const found = self.peek(0);
        const line = if (found.kind == .end and self.tokens.len > 0) self.tokens[self.tokens.len - 1].line else found.line;
        const file = if (found.kind == .end and self.tokens.len > 0) self.tokens[self.tokens.len - 1].file else found.file;
        self.diagnostic = .{ .line = line, .file = file, .message = message, .near = found.text };
        return error.ParseFailed;
    }
};
