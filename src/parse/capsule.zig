const std = @import("std");
const ast = @import("ast.zig");
const lex = @import("../lex/token.zig");
const Token = @import("../pp/token.zig").Token;

pub const max_capsules = 4096;
pub const max_bucket_capsules = 32;
pub const max_tokens = 8192;
pub const max_events = 8192;

pub const TokenSig = struct {
    kind: lex.Kind,
    punctuator: lex.Punctuator,
    text: []const u8,
};

pub const NodeSig = struct {
    tag: ast.Tag,
    token: u32,
    size: u32,
};

pub const NoteSig = struct {
    node: u32,
    note: ast.Note,
};

pub const ScopeAction = struct {
    name: []const u8,
    kind: ast.ScopeKind,
};

pub const ScopeEvent = union(enum) {
    lookup: ScopeAction,
    declare: ScopeAction,
    enter,
    leave,
};

pub const BucketKey = struct {
    prefix: u8,
    hash: u64,
};

pub const Input = struct {
    tokens: []const TokenSig,
    nodes: []const NodeSig,
    notes: []const NoteSig,
    events: []const ScopeEvent,
    top_level: []const ScopeAction,
};

pub const Capsule = struct {
    key: BucketKey,
    tokens: []const TokenSig,
    nodes: []const NodeSig,
    notes: []const NoteSig,
    events: []const ScopeEvent,
    top_level: []const ScopeAction,
};

pub fn prefixKey(sigs: []const TokenSig) BucketKey {
    const prefix: u8 = @intCast(@min(sigs.len, 3));
    var hasher = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    for (sigs[0..prefix]) |sig| {
        const kind: u8 = @intCast(@backingInt(sig.kind));
        const punctuator: u8 = @intCast(@backingInt(sig.punctuator));
        hasher.update(&.{kind});
        hasher.update(&.{punctuator});
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(sig.text.len), .little);
        hasher.update(&length);
        hasher.update(sig.text);
    }
    return .{ .prefix = prefix, .hash = hasher.final() };
}

pub const Recorder = struct {
    arena: std.mem.Allocator,
    events: std.ArrayList(ScopeEvent) = .empty,
    top_level: std.ArrayList(ScopeAction) = .empty,
    depth: usize = 0,
    valid: bool = true,

    pub fn lookup(self: *Recorder, name: []const u8, kind: ast.ScopeKind) void {
        if (!self.valid) return;
        if (self.events.items.len >= max_events) {
            self.valid = false;
            return;
        }
        self.events.append(self.arena, .{ .lookup = .{ .name = name, .kind = kind } }) catch {
            self.valid = false;
        };
    }

    pub fn declare(self: *Recorder, name: []const u8, kind: ast.ScopeKind) !void {
        if (!self.valid) return;
        if (self.events.items.len >= max_events or self.top_level.items.len >= max_events) {
            self.valid = false;
            return;
        }
        try self.events.append(self.arena, .{ .declare = .{ .name = name, .kind = kind } });
        if (self.depth == 0) {
            try self.top_level.append(self.arena, .{ .name = name, .kind = kind });
        }
    }

    pub fn enter(self: *Recorder) void {
        if (!self.valid) return;
        if (self.events.items.len >= max_events) {
            self.valid = false;
            return;
        }
        self.events.append(self.arena, .enter) catch {
            self.valid = false;
            return;
        };
        self.depth += 1;
    }

    pub fn leave(self: *Recorder) void {
        if (!self.valid) return;
        if (self.depth == 0) {
            self.valid = false;
            return;
        }
        if (self.events.items.len >= max_events) {
            self.valid = false;
            return;
        }
        self.events.append(self.arena, .leave) catch {
            self.valid = false;
            return;
        };
        self.depth -= 1;
    }
};

pub const Cache = struct {
    pub const Stats = struct {
        hits: usize,
        misses: usize,
        entries: usize,
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    buckets: std.AutoHashMapUnmanaged(BucketKey, std.ArrayListUnmanaged(*Capsule)) = .empty,
    mutex: std.Io.Mutex = .init,
    hits: usize = 0,
    misses: usize = 0,
    entries: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Cache {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Cache) void {
        var lists = self.buckets.valueIterator();
        while (lists.next()) |list| list.deinit(self.gpa);
        self.buckets.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn candidates(
        self: *Cache,
        arena: std.mem.Allocator,
        keys: []const BucketKey,
    ) ![]const *Capsule {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var count: usize = 0;
        for (keys) |key| {
            if (self.buckets.get(key)) |list| count += list.items.len;
        }
        if (count == 0) return &.{};

        const result = try arena.alloc(*Capsule, count);
        var at: usize = 0;
        for (keys) |key| {
            const list = self.buckets.get(key) orelse continue;
            @memcpy(result[at..][0..list.items.len], list.items);
            at += list.items.len;
        }
        return result;
    }

    pub fn store(self: *Cache, input: Input) !void {
        if (input.tokens.len == 0 or input.tokens.len > max_tokens or
            input.nodes.len == 0 or input.events.len > max_events)
        {
            return;
        }
        const key = prefixKey(input.tokens);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.entries >= max_capsules) return;
        if (self.buckets.get(key)) |list| {
            if (list.items.len >= max_bucket_capsules) return;
        }

        const alloc = self.arena.allocator();
        const tokens = try alloc.alloc(TokenSig, input.tokens.len);
        for (input.tokens, tokens) |source, *dest| {
            dest.* = .{
                .kind = source.kind,
                .punctuator = source.punctuator,
                .text = try alloc.dupe(u8, source.text),
            };
        }
        const nodes = try alloc.dupe(NodeSig, input.nodes);
        const notes = try alloc.dupe(NoteSig, input.notes);
        const events = try alloc.alloc(ScopeEvent, input.events.len);
        for (input.events, events) |source, *dest| {
            dest.* = try cloneEvent(alloc, source);
        }
        const top_level = try alloc.alloc(ScopeAction, input.top_level.len);
        for (input.top_level, top_level) |source, *dest| {
            dest.* = .{ .name = try alloc.dupe(u8, source.name), .kind = source.kind };
        }
        const capsule = try alloc.create(Capsule);
        capsule.* = .{
            .key = key,
            .tokens = tokens,
            .nodes = nodes,
            .notes = notes,
            .events = events,
            .top_level = top_level,
        };

        const entry = try self.buckets.getOrPut(self.gpa, key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.gpa, capsule);
        self.entries += 1;
    }

    pub fn recordHit(self: *Cache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.hits += 1;
    }

    pub fn recordMiss(self: *Cache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.misses += 1;
    }

    pub fn stats(self: *Cache) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .hits = self.hits, .misses = self.misses, .entries = self.entries };
    }
};

fn cloneEvent(arena: std.mem.Allocator, event: ScopeEvent) !ScopeEvent {
    return switch (event) {
        .lookup => |action| .{ .lookup = .{
            .name = try arena.dupe(u8, action.name),
            .kind = action.kind,
        } },
        .declare => |action| .{ .declare = .{
            .name = try arena.dupe(u8, action.name),
            .kind = action.kind,
        } },
        .enter => .enter,
        .leave => .leave,
    };
}

pub fn tokenSig(token: Token) TokenSig {
    return .{
        .kind = token.kind,
        .punctuator = token.punctuator,
        .text = token.text,
    };
}
