const std = @import("std");
const ast = @import("ast.zig");
const lex = @import("../lex/token.zig");
const Token = @import("../pp/token.zig").Token;

pub const max_capsules = 4096;
pub const max_bucket_capsules = 64;
pub const max_prefix = 8;
pub const max_tokens = 8192;
pub const max_events = 8192;
pub const max_validations = 8192;
pub const max_nodes = max_tokens * 8;
pub const max_store_bytes = 8 * 1024 * 1024;
const store_header_len = 51;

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
        const decoded = decodeStore(temporary.allocator(), key, data) catch return;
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
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        try encodePayload(self.gpa, &payload, list.items);
        if (payload.items.len > max_store_bytes - store_header_len) return;

        const entry = try self.gpa.alloc(u8, store_header_len + payload.items.len);
        defer self.gpa.free(entry);
        @memcpy(entry[0..4], store_magic);
        std.mem.writeInt(u16, entry[4..6], store_version, .little);
        entry[6] = key.prefix;
        std.mem.writeInt(u64, entry[7..15], key.hash, .little);
        std.mem.writeInt(u32, entry[15..19], @intCast(payload.items.len), .little);
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(entry[6..19]);
        hasher.update(payload.items);
        hasher.final(entry[19..51]);
        @memcpy(entry[store_header_len..], payload.items);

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

const store_magic = "IGSM";
const store_version: u16 = 9;
const StoreError = error{ CorruptStore, StoreTooLarge, OutOfMemory };

fn storeName(key: BucketKey, buffer: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "p{d}-{x}.igsem", .{ key.prefix, key.hash }) catch unreachable;
}

fn storePath(gpa: std.mem.Allocator, directory: []const u8, key: BucketKey) ![]u8 {
    var buffer: [64]u8 = undefined;
    const name = storeName(key, &buffer);
    return std.fs.path.join(gpa, &.{ directory, name });
}

fn putU8(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u8) !void {
    try list.append(gpa, value);
}

fn putU32(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u32) !void {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, value, .little);
    try list.appendSlice(gpa, &raw);
}

fn putString(list: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) !void {
    const length = std.math.cast(u32, text.len) orelse return error.StoreTooLarge;
    try putU32(list, gpa, length);
    try list.appendSlice(gpa, text);
}

fn putToken(list: *std.ArrayList(u8), gpa: std.mem.Allocator, token: TokenSig) !void {
    try putU8(list, gpa, @intCast(@backingInt(token.kind)));
    try putU8(list, gpa, @intCast(@backingInt(token.punctuator)));
    try putString(list, gpa, token.text);
}

fn putNode(list: *std.ArrayList(u8), gpa: std.mem.Allocator, node: NodeSig) !void {
    try putU8(list, gpa, @intCast(@backingInt(node.tag)));
    try putU32(list, gpa, node.token);
    try putU32(list, gpa, node.size);
}

fn putNote(list: *std.ArrayList(u8), gpa: std.mem.Allocator, saved: NoteSig) !void {
    try putU32(list, gpa, saved.node);
    var flags: u8 = 0;
    if (saved.note.packed_layout) flags |= 1;
    if (saved.note.unsupported) flags |= 2;
    if (saved.note.weak) flags |= 4;
    if (saved.note.transparent) flags |= 8;
    if (saved.note.tail) flags |= 16;
    if (saved.note.preserve_none) flags |= 32;
    if (saved.note.preserve_most) flags |= 64;
    try putU8(list, gpa, flags);
    var flags2: u8 = 0;
    if (saved.note.constructor != null) flags2 |= 1;
    if (saved.note.destructor != null) flags2 |= 2;
    if (saved.note.visibility) |visibility| flags2 |= @as(u8, @backingInt(visibility) + 1) << 2;
    try putU8(list, gpa, flags2);
    try putU32(list, gpa, saved.note.alignment);
    try putU32(list, gpa, saved.note.mode);
    try putU32(list, gpa, saved.note.bounds);
    if (saved.note.symbol) |symbol| {
        try putU8(list, gpa, 1);
        try putU32(list, gpa, symbol);
    } else {
        try putU8(list, gpa, 0);
    }
    if (saved.note.convention) |name| {
        try putU8(list, gpa, 1);
        try putU32(list, gpa, name);
    } else {
        try putU8(list, gpa, 0);
    }
    try putU8(list, gpa, @intFromBool(saved.note.secret));
    if (saved.note.gc) |strategy| {
        try putU8(list, gpa, 1);
        try putU32(list, gpa, strategy);
    } else {
        try putU8(list, gpa, 0);
    }
    try putU8(list, gpa, @intFromBool(saved.note.gc_ref));
    if (saved.note.cleanup) |name| {
        try putU8(list, gpa, 1);
        try putU32(list, gpa, name);
    } else {
        try putU8(list, gpa, 0);
    }
    if (saved.note.section) |name| {
        try putU8(list, gpa, 1);
        try putU32(list, gpa, name);
    } else {
        try putU8(list, gpa, 0);
    }
    if (saved.note.constructor) |priority| try putU32(list, gpa, priority);
    if (saved.note.destructor) |priority| try putU32(list, gpa, priority);
}

fn putAction(list: *std.ArrayList(u8), gpa: std.mem.Allocator, action: ScopeAction) !void {
    try putString(list, gpa, action.name);
    try putU8(list, gpa, @intCast(@backingInt(action.kind)));
}

fn putEvent(list: *std.ArrayList(u8), gpa: std.mem.Allocator, event: ScopeEvent) !void {
    switch (event) {
        .lookup => |action| {
            try putU8(list, gpa, 0);
            try putAction(list, gpa, action);
        },
        .declare => |action| {
            try putU8(list, gpa, 1);
            try putAction(list, gpa, action);
        },
        .enter => try putU8(list, gpa, 2),
        .leave => try putU8(list, gpa, 3),
    }
}

fn putTokens(list: *std.ArrayList(u8), gpa: std.mem.Allocator, tokens: []const TokenSig) !void {
    try putU32(list, gpa, @intCast(tokens.len));
    for (tokens) |token| try putToken(list, gpa, token);
}

fn putNodes(list: *std.ArrayList(u8), gpa: std.mem.Allocator, nodes: []const NodeSig) !void {
    try putU32(list, gpa, @intCast(nodes.len));
    for (nodes) |node| try putNode(list, gpa, node);
}

fn putNotes(list: *std.ArrayList(u8), gpa: std.mem.Allocator, notes: []const NoteSig) !void {
    try putU32(list, gpa, @intCast(notes.len));
    for (notes) |note| try putNote(list, gpa, note);
}

fn encodePayload(gpa: std.mem.Allocator, list: *std.ArrayList(u8), capsules: []const *Capsule) !void {
    if (capsules.len > max_bucket_capsules) return error.StoreTooLarge;
    try putU32(list, gpa, @intCast(capsules.len));
    for (capsules) |capsule| {
        try putTokens(list, gpa, capsule.tokens);
        try putNodes(list, gpa, capsule.nodes);
        try putNotes(list, gpa, capsule.notes);
        if (capsule.lazy_body) |body| {
            try putU8(list, gpa, 1);
            try putNodes(list, gpa, body.nodes);
            try putNotes(list, gpa, body.notes);
        } else {
            try putU8(list, gpa, 0);
        }
        try putU32(list, gpa, @intCast(capsule.events.len));
        for (capsule.events) |event| try putEvent(list, gpa, event);
        try putU32(list, gpa, @intCast(capsule.top_level.len));
        for (capsule.top_level) |action| try putAction(list, gpa, action);
    }
}

const Reader = struct {
    data: []const u8,
    index: usize = 0,

    fn remaining(self: *const Reader) usize {
        return self.data.len - self.index;
    }

    fn take(self: *Reader, count: usize) ![]const u8 {
        if (count > self.remaining()) return error.CorruptStore;
        const result = self.data[self.index..][0..count];
        self.index += count;
        return result;
    }

    fn byte(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }

    fn readU32(self: *Reader) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn flag(self: *Reader) !bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.CorruptStore,
        };
    }

    fn string(self: *Reader, arena: std.mem.Allocator) ![]const u8 {
        const length = try self.readU32();
        const bytes = try self.take(length);
        return arena.dupe(u8, bytes);
    }
};

fn enumFromByte(comptime T: type, raw: u8) !T {
    inline for (@typeInfo(T).@"enum".field_values) |field_value| {
        if (field_value == raw) return @fromBackingInt(@intCast(raw));
    }
    return error.CorruptStore;
}

fn readTokens(reader: *Reader, arena: std.mem.Allocator) ![]const TokenSig {
    const count = try reader.readU32();
    if (count > max_tokens or count > reader.remaining() / 6) return error.CorruptStore;
    const result = try arena.alloc(TokenSig, count);
    for (result) |*token| {
        token.* = .{
            .kind = try enumFromByte(lex.Kind, try reader.byte()),
            .punctuator = try enumFromByte(lex.Punctuator, try reader.byte()),
            .text = try reader.string(arena),
        };
    }
    return result;
}

fn readNodes(reader: *Reader, arena: std.mem.Allocator) ![]const NodeSig {
    const count = try reader.readU32();
    if (count > max_nodes or count > reader.remaining() / 9) return error.CorruptStore;
    const result = try arena.alloc(NodeSig, count);
    for (result) |*node| {
        node.* = .{
            .tag = try enumFromByte(ast.Tag, try reader.byte()),
            .token = try reader.readU32(),
            .size = try reader.readU32(),
        };
    }
    return result;
}

fn readNotes(reader: *Reader, arena: std.mem.Allocator) ![]const NoteSig {
    const count = try reader.readU32();
    if (count > max_nodes or count > reader.remaining() / 20) return error.CorruptStore;
    const result = try arena.alloc(NoteSig, count);
    for (result) |*saved| {
        const node = try reader.readU32();
        const flags = try reader.byte();
        if (flags & 0x80 != 0 or flags & 96 == 96) return error.CorruptStore;
        const flags2 = try reader.byte();
        if (flags2 & 0xf0 != 0) return error.CorruptStore;
        const visibility_code = (flags2 >> 2) & 3;
        var note = ast.Note{
            .packed_layout = flags & 1 != 0,
            .alignment = try reader.readU32(),
            .mode = @intCast(try reader.readU32()),
            .bounds = try reader.readU32(),
            .unsupported = flags & 2 != 0,
            .weak = flags & 4 != 0,
            .visibility = if (visibility_code == 0) null else @fromBackingInt(@intCast(visibility_code - 1)),
            .transparent = flags & 8 != 0,
            .tail = flags & 16 != 0,
            .preserve_none = flags & 32 != 0,
            .preserve_most = flags & 64 != 0,
        };
        if (try reader.flag()) note.symbol = try reader.readU32();
        if (try reader.flag()) note.convention = try reader.readU32();
        note.secret = try reader.flag();
        if (try reader.flag()) note.gc = try reader.readU32();
        note.gc_ref = try reader.flag();
        if (try reader.flag()) note.cleanup = try reader.readU32();
        if (try reader.flag()) note.section = try reader.readU32();
        if (flags2 & 1 != 0) note.constructor = try readPriority(reader);
        if (flags2 & 2 != 0) note.destructor = try readPriority(reader);
        saved.* = .{ .node = node, .note = note };
    }
    return result;
}

fn readPriority(reader: *Reader) !u16 {
    return std.math.cast(u16, try reader.readU32()) orelse error.CorruptStore;
}

fn readAction(reader: *Reader, arena: std.mem.Allocator) !ScopeAction {
    return .{
        .name = try reader.string(arena),
        .kind = try enumFromByte(ast.ScopeKind, try reader.byte()),
    };
}

fn readEvent(reader: *Reader, arena: std.mem.Allocator) !ScopeEvent {
    return switch (try reader.byte()) {
        0 => .{ .lookup = try readAction(reader, arena) },
        1 => .{ .declare = try readAction(reader, arena) },
        2 => .enter,
        3 => .leave,
        else => error.CorruptStore,
    };
}

fn decodeStore(arena: std.mem.Allocator, key: BucketKey, data: []const u8) StoreError![]const *Capsule {
    if (data.len < store_header_len or !std.mem.eql(u8, data[0..4], store_magic)) return error.CorruptStore;
    if (std.mem.readInt(u16, data[4..6], .little) != store_version) return error.CorruptStore;
    if (data[6] != key.prefix) return error.CorruptStore;
    if (std.mem.readInt(u64, data[7..15], .little) != key.hash) return error.CorruptStore;
    const payload_len = std.mem.readInt(u32, data[15..19], .little);
    if (payload_len != data.len - store_header_len) return error.CorruptStore;
    const payload = data[store_header_len..];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(data[6..19]);
    hasher.update(payload);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    if (!std.mem.eql(u8, data[19..51], &digest)) return error.CorruptStore;

    var reader = Reader{ .data = payload };
    const count = try reader.readU32();
    if (count == 0 or count > max_bucket_capsules or count > reader.remaining() / 8) return error.CorruptStore;
    const result = try arena.alloc(*Capsule, count);
    for (result) |*slot| {
        const tokens = try readTokens(&reader, arena);
        const nodes = try readNodes(&reader, arena);
        const notes = try readNotes(&reader, arena);
        const lazy_body: ?ast.BodyRecipe = if (try reader.flag()) .{
            .nodes = try readNodes(&reader, arena),
            .notes = try readNotes(&reader, arena),
        } else null;
        const event_count = try reader.readU32();
        if (event_count > max_events) return error.CorruptStore;
        const events = try arena.alloc(ScopeEvent, event_count);
        for (events) |*event| event.* = try readEvent(&reader, arena);
        const action_count = try reader.readU32();
        if (action_count > max_events or action_count > reader.remaining() / 5) return error.CorruptStore;
        const top_level = try arena.alloc(ScopeAction, action_count);
        for (top_level) |*action| action.* = try readAction(&reader, arena);
        const capsule = try arena.create(Capsule);
        capsule.* = .{
            .key = key,
            .tokens = tokens,
            .nodes = nodes,
            .notes = notes,
            .lazy_body = lazy_body,
            .events = events,
            .top_level = top_level,
        };
        slot.* = capsule;
    }
    if (reader.index != payload.len) return error.CorruptStore;
    return result;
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
