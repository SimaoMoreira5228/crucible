const std = @import("std");
const ast = @import("ast.zig");
const lex = @import("../lex/token.zig");
const Token = @import("../pp/token.zig").Token;
const capsule_store = @import("capsule_store.zig");

pub const max_capsules = 4096;
pub const max_bucket_capsules = 64;
pub const max_prefix = 8;
pub const max_tokens = 8192;
pub const max_events = 8192;
pub const max_validations = 8192;
pub const max_nodes = max_tokens * 8;
pub const max_store_bytes = 8 * 1024 * 1024;

pub const TokenSig = struct {
    kind: lex.Kind,
    punctuator: lex.Punctuator,
    text: []const u8,
};

pub const NodeSig = ast.NodeRecipe;
pub const NoteSig = ast.NoteRecipe;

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

pub const ValidationKey = struct {
    prefix: ast.PrefixHash,
    pack: u64,
    flags: u8,
};

pub const Input = struct {
    tokens: []const TokenSig,
    nodes: []const NodeSig,
    notes: []const NoteSig,
    lazy_body: ?ast.BodyRecipe = null,
    events: []const ScopeEvent,
    top_level: []const ScopeAction,
};

const Expected = struct {
    size: u64,
    digest: [32]u8,
};

pub const max_expected_entries = 4096;

pub const Capsule = struct {
    key: BucketKey,
    tokens: []const TokenSig,
    nodes: []const NodeSig,
    notes: []const NoteSig,
    lazy_body: ?ast.BodyRecipe = null,
    events: []const ScopeEvent,
    top_level: []const ScopeAction,
};

pub fn hashToken(hasher: *std.hash.Wyhash, sig: TokenSig) void {
    const kind: u8 = @intCast(@backingInt(sig.kind));
    const punctuator: u8 = @intCast(@backingInt(sig.punctuator));
    hasher.update(&.{kind});
    hasher.update(&.{punctuator});
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(sig.text.len), .little);
    hasher.update(&length);
    hasher.update(sig.text);
}

pub fn prefixKey(sigs: []const TokenSig) BucketKey {
    const prefix: u8 = @intCast(@min(sigs.len, max_prefix));
    var hasher = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    for (sigs[0..prefix]) |sig| hashToken(&hasher, sig);
    return .{ .prefix = prefix, .hash = hasher.final() };
}

pub fn prefixKeys(sigs: []const TokenSig, keys: []BucketKey) void {
    var hasher = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    for (sigs, 0..) |sig, index| {
        if (index >= keys.len) break;
        hashToken(&hasher, sig);
        var snapshot = hasher;
        keys[index] = .{
            .prefix = @intCast(index + 1),
            .hash = snapshot.final(),
        };
    }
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
    directory: ?[]const u8 = null,
    read_only: bool = false,
    expected_only: bool = false,
    expected: std.StringHashMapUnmanaged(Expected) = .empty,
    buckets: std.AutoHashMapUnmanaged(BucketKey, std.ArrayListUnmanaged(*Capsule)) = .empty,
    checked: std.AutoHashMapUnmanaged(BucketKey, void) = .empty,
    validated: std.AutoHashMapUnmanaged(ValidationKey, void) = .empty,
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

    pub fn initPersistent(gpa: std.mem.Allocator, io: std.Io, directory: []const u8) !Cache {
        var cache = init(gpa, io);
        errdefer cache.deinit();
        cache.directory = try gpa.dupe(u8, directory);
        std.Io.Dir.cwd().createDirPath(io, directory) catch {};
        return cache;
    }

    pub fn initReadOnly(gpa: std.mem.Allocator, io: std.Io, directory: []const u8) !Cache {
        var cache = init(gpa, io);
        errdefer cache.deinit();
        cache.directory = try gpa.dupe(u8, directory);
        cache.read_only = true;
        return cache;
    }

    pub fn requireExpected(self: *Cache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.expected_only = true;
    }

    pub fn addExpected(self: *Cache, name: []const u8, size: u64, digest: [32]u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.expected.count() >= max_expected_entries) return error.TooManyIndexEntries;
        if (self.expected.contains(name)) return error.DuplicateIndexEntry;
        const owned = try self.arena.allocator().dupe(u8, name);
        try self.expected.put(self.gpa, owned, .{ .size = size, .digest = digest });
    }

    pub fn deinit(self: *Cache) void {
        var lists = self.buckets.valueIterator();
        while (lists.next()) |list| list.deinit(self.gpa);
        self.buckets.deinit(self.gpa);
        self.checked.deinit(self.gpa);
        self.validated.deinit(self.gpa);
        self.expected.deinit(self.gpa);
        self.arena.deinit();
        if (self.directory) |directory| self.gpa.free(directory);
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
            if (self.directory != null and !self.checked.contains(key)) {
                try self.checked.put(self.gpa, key, {});
                try self.loadLocked(key);
            }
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
        const lazy_body: ?ast.BodyRecipe = if (input.lazy_body) |body| .{
            .nodes = try alloc.dupe(NodeSig, body.nodes),
            .notes = try alloc.dupe(NoteSig, body.notes),
        } else null;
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
            .lazy_body = lazy_body,
            .events = events,
            .top_level = top_level,
        };

        const entry = try self.buckets.getOrPut(self.gpa, key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.gpa, capsule);
        if (self.directory != null) try self.checked.put(self.gpa, key, {});
        self.entries += 1;
        if (!self.read_only) self.persistLocked(key) catch {};
    }

    fn loadLocked(self: *Cache, key: BucketKey) !void {
        const directory = self.directory orelse return;
        const path = try storePath(self.gpa, directory, key);
        defer self.gpa.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.gpa,
            .limited(max_store_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer self.gpa.free(data);
        if (self.expected_only) {
            var name_buffer: [64]u8 = undefined;
            const name = storeName(key, &name_buffer);
            const expected = self.expected.get(name) orelse return;
            if (data.len != expected.size) return;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            if (!std.mem.eql(u8, &digest, &expected.digest)) return;
        }

        var temporary: std.heap.ArenaAllocator = .init(self.gpa);
        defer temporary.deinit();
        const decoded = capsule_store.decode(temporary.allocator(), key, data) catch return;
        if (decoded.len == 0) return;
        const alloc = self.arena.allocator();
        const entry = try self.buckets.getOrPut(self.gpa, key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        for (decoded) |source| {
            const copy = try cloneCapsule(alloc, source);
            try entry.value_ptr.append(self.gpa, copy);
            self.entries += 1;
        }
    }

    fn persistLocked(self: *Cache, key: BucketKey) !void {
        const directory = self.directory orelse return;
        const list = self.buckets.get(key) orelse return;
        const entry = try capsule_store.encode(self.gpa, key, list.items) orelse return;
        defer self.gpa.free(entry);

        const path = try storePath(self.gpa, directory, key);
        defer self.gpa.free(path);
        std.Io.Dir.cwd().createDirPath(self.io, directory) catch {};

        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name: [40]u8 = undefined;
        const name = std.fmt.bufPrint(&temp_name, ".semantic-{s}.tmp", .{nonce_hex}) catch unreachable;
        const temp_path = try std.fs.path.join(self.gpa, &.{ directory, name });
        defer self.gpa.free(temp_path);

        const cwd = std.Io.Dir.cwd();
        const file = cwd.createFile(self.io, temp_path, .{ .exclusive = true }) catch return;
        file.writeStreamingAll(self.io, entry) catch {
            file.close(self.io);
            cwd.deleteFile(self.io, temp_path) catch {};
            return;
        };
        file.close(self.io);
        cwd.rename(temp_path, cwd, path, self.io) catch {
            cwd.deleteFile(self.io, path) catch {};
            cwd.rename(temp_path, cwd, path, self.io) catch {
                cwd.deleteFile(self.io, temp_path) catch {};
                return;
            };
        };
    }

    pub fn isValidated(self: *Cache, key: ValidationKey) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.validated.contains(key);
    }

    pub fn markValidated(self: *Cache, key: ValidationKey) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.validated.count() >= max_validations) return;
        if (self.validated.contains(key)) return;
        try self.validated.put(self.gpa, key, {});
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

fn storeName(key: BucketKey, buffer: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "p{d}-{x}.igsem", .{ key.prefix, key.hash }) catch unreachable;
}

fn storePath(gpa: std.mem.Allocator, directory: []const u8, key: BucketKey) ![]u8 {
    var buffer: [64]u8 = undefined;
    const name = storeName(key, &buffer);
    return std.fs.path.join(gpa, &.{ directory, name });
}

fn cloneTokens(arena: std.mem.Allocator, tokens: []const TokenSig) ![]const TokenSig {
    const result = try arena.alloc(TokenSig, tokens.len);
    for (tokens, result) |source, *dest| {
        dest.* = .{
            .kind = source.kind,
            .punctuator = source.punctuator,
            .text = try arena.dupe(u8, source.text),
        };
    }
    return result;
}

fn cloneAction(arena: std.mem.Allocator, action: ScopeAction) !ScopeAction {
    return .{ .name = try arena.dupe(u8, action.name), .kind = action.kind };
}

fn cloneCapsule(arena: std.mem.Allocator, source: *const Capsule) !*Capsule {
    const capsule = try arena.create(Capsule);
    const events = try arena.alloc(ScopeEvent, source.events.len);
    for (source.events, events) |event, *dest| dest.* = try cloneEvent(arena, event);
    const top_level = try arena.alloc(ScopeAction, source.top_level.len);
    for (source.top_level, top_level) |action, *dest| dest.* = try cloneAction(arena, action);
    var lazy_body: ?ast.BodyRecipe = null;
    if (source.lazy_body) |body| {
        lazy_body = .{
            .nodes = try arena.dupe(NodeSig, body.nodes),
            .notes = try arena.dupe(NoteSig, body.notes),
        };
    }
    capsule.* = .{
        .key = source.key,
        .tokens = try cloneTokens(arena, source.tokens),
        .nodes = try arena.dupe(NodeSig, source.nodes),
        .notes = try arena.dupe(NoteSig, source.notes),
        .lazy_body = lazy_body,
        .events = events,
        .top_level = top_level,
    };
    return capsule;
}
