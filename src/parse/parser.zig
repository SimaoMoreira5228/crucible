const std = @import("std");
const Token = @import("../pp/token.zig").Token;
const lex = @import("../lex/token.zig");
const identifiers = @import("../lex/identifiers.zig");
const ast = @import("ast.zig");
const capsule = @import("capsule.zig");
const declaration = @import("declaration.zig");
const cancel_mod = @import("../cancel.zig");

const Keyword = identifiers.Keyword;
const Identifiers = identifiers.Identifiers;
const Id = identifiers.Id;

pub const Error = error{ ParseFailed, OutOfMemory, Cancelled };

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
    cancel: ?cancel_mod.Cancellation = null,
    hash_primary: std.hash.Wyhash,
    hash_secondary: std.hash.Wyhash,
    hash_cursor: u32 = 0,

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
            .hash_primary = std.hash.Wyhash.init(0x9e3779b97f4a7c15),
            .hash_secondary = std.hash.Wyhash.init(0x517cc1b727220a95),
        };
        for (builtin_types) |name| {
            try self.scopes.declare(arena, try names.intern(gpa, name), .type_name);
        }
        return self;
    }

    pub fn parse(self: *Parser) Error!ast.Ast {
        try self.tree.nodes.ensureTotalCapacity(self.arena, self.tokens.len);
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();
        while (self.at < self.tokens.len) {
            if (self.cancel) |cancel| try cancel.check();
            const before_nodes = self.tree.nodes.len;
            if (self.cacheEligible()) {
                _ = scratch_state.reset(.retain_capacity);
                const scratch = scratch_state.allocator();
                if (!try self.replayCapsule(scratch)) try self.parseCaptured(scratch);
            } else {
                try declaration.external(self);
            }
            try self.recordPrefix(before_nodes);
        }
        try self.add(.translation_unit, 0, 0);
        return self.tree;
    }

    fn recordPrefix(self: *Parser, before_nodes: usize) Error!void {
        if (self.at > self.hash_cursor) {
            for (self.tokens[self.hash_cursor..self.at]) |token| {
                const sig = capsule.tokenSig(token);
                capsule.hashToken(&self.hash_primary, sig);
                capsule.hashToken(&self.hash_secondary, sig);
            }
            self.hash_cursor = self.at;
        }
        if (self.capsule_cache == null or self.tree.nodes.len == before_nodes) return;
        const root: u32 = @intCast(self.tree.nodes.len - 1);
        if (self.tree.nodes.get(root).tag != .function_definition) return;
        var primary = self.hash_primary;
        var secondary = self.hash_secondary;
        try self.tree.prefix_hashes.put(self.arena, root, .{
            .primary = primary.final(),
            .secondary = secondary.final(),
        });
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
        const count = @min(remaining, capsule.max_prefix);
        var sigs: [capsule.max_prefix]capsule.TokenSig = undefined;
        var keys: [capsule.max_prefix]capsule.BucketKey = undefined;
        for (0..count) |index| {
            sigs[index] = capsule.tokenSig(self.tokens[self.at + index]);
        }
        capsule.prefixKeys(sigs[0..count], keys[0..count]);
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
            if (note.convention) |offset| note.convention = start_token + offset;
            if (note.gc) |offset| note.gc = start_token + offset;
            const node_index: u32 = @intCast(start_node + saved.node);
            try self.tree.notes.put(self.arena, node_index, note);
        }
        if (candidate.lazy_body) |recipe| {
            const root_index: u32 = @intCast(self.tree.nodes.len - 1);
            try self.tree.lazy_bodies.put(self.arena, root_index, .{
                .recipe = recipe,
                .token_base = start_token,
            });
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
        const root_index = end_node - 1;
        const root_node = self.tree.nodes.get(root_index);
        var split_body = false;
        var body_start = end_node;
        if (root_node.tag == .function_definition and node_count >= 2) {
            const body_root = self.tree.nodes.get(root_index - 1);
            if (body_root.tag == .compound and body_root.size <= node_count - 1) {
                const computed = root_index - body_root.size;
                if (computed >= start_node) {
                    split_body = true;
                    body_start = computed;
                }
            }
        }
        const header_children = if (split_body) body_start - start_node else node_count - 1;
        const header_count = header_children + 1;
        const node_sigs = try scratch.alloc(capsule.NodeSig, header_count);
        for (node_sigs[0..header_children], start_node..start_node + header_children) |*dest, index| {
            const node = self.tree.nodes.get(index);
            if (node.token < start_token or node.token >= end_token) return;
            dest.* = .{
                .tag = node.tag,
                .token = node.token - start_token,
                .size = node.size,
            };
        }
        if (root_node.token < start_token or root_node.token >= end_token) return;
        node_sigs[header_children] = .{
            .tag = root_node.tag,
            .token = root_node.token - start_token,
            .size = if (split_body) @intCast(header_count) else root_node.size,
        };

        var body_recipe: ?ast.BodyRecipe = null;
        var body_notes: std.ArrayList(capsule.NoteSig) = .empty;
        if (split_body) {
            const body_count = root_index - body_start;
            const body_nodes = try scratch.alloc(capsule.NodeSig, body_count);
            for (body_nodes, body_start..root_index) |*dest, index| {
                const node = self.tree.nodes.get(index);
                if (node.token < start_token or node.token >= end_token) return;
                dest.* = .{
                    .tag = node.tag,
                    .token = node.token - start_token,
                    .size = node.size,
                };
            }
            body_recipe = .{ .nodes = body_nodes, .notes = &.{} };
        }

        var notes: std.ArrayList(capsule.NoteSig) = .empty;
        for (start_node..end_node) |index| {
            const found = self.tree.notes.get(@intCast(index)) orelse continue;
            var note = found;
            if (note.symbol) |symbol_index| {
                if (symbol_index < start_token or symbol_index >= end_token) return;
                note.symbol = symbol_index - start_token;
            }
            if (note.convention) |name_index| {
                if (name_index < start_token or name_index >= end_token) return;
                note.convention = name_index - start_token;
            }
            if (note.gc) |name_index| {
                if (name_index < start_token or name_index >= end_token) return;
                note.gc = name_index - start_token;
            }
            if (split_body and index >= body_start and index < root_index) {
                try body_notes.append(scratch, .{ .node = @intCast(index - body_start), .note = note });
                continue;
            }
            const relative: u32 = if (split_body and index == root_index)
                @intCast(header_children)
            else
                @intCast(index - start_node);
            try notes.append(scratch, .{ .node = relative, .note = note });
        }
        if (body_recipe) |*recipe| recipe.notes = body_notes.items;
        try cache.store(.{
            .tokens = token_sigs,
            .nodes = node_sigs,
            .notes = notes.items,
            .lazy_body = body_recipe,
            .events = recorder.events.items,
            .top_level = recorder.top_level.items,
        });
    }

    pub fn mark(self: *const Parser) usize {
        return self.tree.nodes.len;
    }

    // NOTE: the nodes added since `start` become the children of this one.
    pub fn add(self: *Parser, tag: ast.Tag, token: u32, start: usize) Error!void {
        if (self.cancel) |cancel| try cancel.check();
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
                try self.bracketAttributes();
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
                    try self.pushNote(.{ .bounds = count });
                } else if (std.mem.eql(u8, name.text, "tail") and std.mem.eql(u8, first.text, "ingot")) {
                    try self.pushNote(.{ .tail = true });
                } else if (std.mem.eql(u8, name.text, "musttail") and std.mem.eql(u8, first.text, "clang")) {
                    try self.pushNote(.{ .tail = true });
                } else if (std.mem.eql(u8, name.text, "preserve_none")) {
                    try self.pushNote(.{ .preserve_none = true });
                } else if (std.mem.eql(u8, name.text, "preserve_most")) {
                    try self.pushNote(.{ .preserve_most = true });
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
                    try self.pushNote(.{ .convention = name_index });
                } else if (std.mem.eql(u8, name.text, "secret") and
                    std.mem.eql(u8, first.text, "ingot"))
                {
                    try self.pushNote(.{ .secret = true });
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
                    try self.pushNote(.{ .gc = gc_index });
                } else if (std.mem.eql(u8, name.text, "gc_ref") and
                    std.mem.eql(u8, first.text, "ingot"))
                {
                    try self.pushNote(.{ .gc_ref = true });
                } else if (std.mem.eql(u8, first.text, "ingot")) {
                    return self.fail("unsupported ingot attribute");
                }
            } else {
                try self.skipAttributeEntry();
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
            } else if (std.mem.eql(u8, name, "visibility")) {
                const value = argument orelse return self.fail("visibility requires a string argument");
                if (value.kind != .string or value.text.len < 2) {
                    return self.fail("visibility requires a string argument");
                }
                const spelling = value.text[1 .. value.text.len - 1];
                if (std.mem.eql(u8, spelling, "default")) {
                    note.visibility = .default;
                } else if (std.mem.eql(u8, spelling, "hidden")) {
                    note.visibility = .hidden;
                } else if (std.mem.eql(u8, spelling, "protected")) {
                    note.visibility = .protected;
                } else {
                    return self.fail("unsupported visibility; expected default, hidden or protected");
                }
            } else if (std.mem.eql(u8, name, "constructor") or std.mem.eql(u8, name, "destructor")) {
                if (argument != null) return self.fail("constructor and destructor priorities are not supported yet");
                if (std.mem.eql(u8, name, "constructor")) note.constructor = true else note.destructor = true;
            } else if (std.mem.eql(u8, name, "musttail") or std.mem.eql(u8, name, "tail")) {
                note.tail = true;
            } else if (std.mem.eql(u8, name, "preserve_none")) {
                note.preserve_none = true;
            } else if (std.mem.eql(u8, name, "preserve_most")) {
                note.preserve_most = true;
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
            try self.pushNote(note);
        }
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
        if (self.gcName(note)) |wanted| {
            for (self.pending.items) |existing| {
                if (self.gcName(existing)) |previous| {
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
        if (self.conventionName(note)) |wanted| {
            for (self.pending.items) |existing| {
                if (self.conventionName(existing)) |previous| {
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
