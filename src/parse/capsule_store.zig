const std = @import("std");
const build_id = @import("build_id").hash;
const ast = @import("ast.zig");
const capsule_mod = @import("capsule.zig");
const lex = @import("../lex/token.zig");

const BucketKey = capsule_mod.BucketKey;
const Capsule = capsule_mod.Capsule;
const NodeSig = capsule_mod.NodeSig;
const NoteSig = capsule_mod.NoteSig;
const ScopeAction = capsule_mod.ScopeAction;
const ScopeEvent = capsule_mod.ScopeEvent;
const TokenSig = capsule_mod.TokenSig;
const max_events = capsule_mod.max_events;
const max_nodes = capsule_mod.max_nodes;
const max_store_bytes = capsule_mod.max_store_bytes;
const max_tokens = capsule_mod.max_tokens;
const max_bucket_capsules = capsule_mod.max_bucket_capsules;
const max_capsules = capsule_mod.max_capsules;
const max_prefix = capsule_mod.max_prefix;

const store_header_len = 51;
const store_magic = "IGSM";
const store_version: u16 = 14;
const StoreError = error{ CorruptStore, StoreTooLarge, OutOfMemory };

// NOTE: null when the capsules of a bucket are too large to store.
pub fn encode(gpa: std.mem.Allocator, key: BucketKey, capsules: []const *Capsule) !?[]u8 {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try encodePayload(gpa, &payload, capsules);
    if (payload.items.len > max_store_bytes - store_header_len) return null;

    const entry = try gpa.alloc(u8, store_header_len + payload.items.len);
    @memcpy(entry[0..4], store_magic);
    std.mem.writeInt(u16, entry[4..6], store_version, .little);
    entry[6] = key.prefix;
    std.mem.writeInt(u64, entry[7..15], key.hash, .little);
    std.mem.writeInt(u32, entry[15..19], @intCast(payload.items.len), .little);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(entry[6..19]);
    hasher.update(build_id);
    hasher.update(payload.items);
    hasher.final(entry[19..51]);
    @memcpy(entry[store_header_len..], payload.items);

    return entry;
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
    if (saved.note.common) flags |= 128;
    try putU8(list, gpa, flags);
    var flags2: u8 = 0;
    if (saved.note.constructor != null) flags2 |= 1;
    if (saved.note.destructor != null) flags2 |= 2;
    if (saved.note.visibility) |visibility| flags2 |= @as(u8, @backingInt(visibility) + 1) << 2;
    if (saved.note.gnu_inline) flags2 |= 0x10;
    if (saved.note.always_inline) flags2 |= 0x20;
    if (saved.note.no_inline) flags2 |= 0x40;
    if (saved.note.used) flags2 |= 0x80;
    try putU8(list, gpa, flags2);
    try putU32(list, gpa, saved.note.alignment);
    try putU32(list, gpa, saved.note.mode);
    try putU32(list, gpa, saved.note.vector_size);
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
    try putU8(list, gpa, @intFromBool(saved.note.may_alias));
    try putU8(list, gpa, @intFromBool(saved.note.needs_avx2));
    try putU8(list, gpa, @intFromBool(saved.note.needs_ssse3));
    try putU8(list, gpa, @intFromBool(saved.note.needs_sse41));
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
    if (saved.note.alias) |name| {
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
    if (count > max_nodes or count > reader.remaining() / 25) return error.CorruptStore;
    const result = try arena.alloc(NoteSig, count);
    for (result) |*saved| {
        const node = try reader.readU32();
        const flags = try reader.byte();
        if (flags & 96 == 96) return error.CorruptStore;
        const flags2 = try reader.byte();
        const visibility_code = (flags2 >> 2) & 3;
        var note = ast.Note{
            .packed_layout = flags & 1 != 0,
            .alignment = try reader.readU32(),
            .mode = @intCast(try reader.readU32()),
            .vector_size = try reader.readU32(),
            .bounds = try reader.readU32(),
            .unsupported = flags & 2 != 0,
            .weak = flags & 4 != 0,
            .common = flags & 128 != 0,
            .gnu_inline = flags2 & 0x10 != 0,
            .always_inline = flags2 & 0x20 != 0,
            .no_inline = flags2 & 0x40 != 0,
            .used = flags2 & 0x80 != 0,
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
        note.may_alias = try reader.flag();
        note.needs_avx2 = try reader.flag();
        note.needs_ssse3 = try reader.flag();
        note.needs_sse41 = try reader.flag();
        if (try reader.flag()) note.cleanup = try reader.readU32();
        if (try reader.flag()) note.section = try reader.readU32();
        if (try reader.flag()) note.alias = try reader.readU32();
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

pub fn decode(arena: std.mem.Allocator, key: BucketKey, data: []const u8) StoreError![]const *Capsule {
    if (data.len < store_header_len or !std.mem.eql(u8, data[0..4], store_magic)) return error.CorruptStore;
    if (std.mem.readInt(u16, data[4..6], .little) != store_version) return error.CorruptStore;
    if (data[6] != key.prefix) return error.CorruptStore;
    if (std.mem.readInt(u64, data[7..15], .little) != key.hash) return error.CorruptStore;
    const payload_len = std.mem.readInt(u32, data[15..19], .little);
    if (payload_len != data.len - store_header_len) return error.CorruptStore;
    const payload = data[store_header_len..];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(data[6..19]);
    hasher.update(build_id);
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
