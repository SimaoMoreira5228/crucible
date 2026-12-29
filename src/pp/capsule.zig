const std = @import("std");
const build_id = @import("build_id").hash;
const Token = @import("token.zig").Token;
const TokenFlags = @import("token.zig").Flags;
const lex = @import("../lex/token.zig");
const macro_mod = @import("macro.zig");
const Id = @import("../lex/identifiers.zig").Id;

pub const ContentId = [32]u8;

pub const TemplateToken = struct {
    kind: lex.Kind,
    punctuator: lex.Punctuator,
    flags: TokenFlags,
    text: []const u8,
    line: u32,
};

pub const MacroTemplate = struct {
    body: []const TemplateToken = &.{},
    parameters: []const []const u8 = &.{},
    function_like: bool = false,
    variadic: bool = false,
    builtin: macro_mod.Builtin = .none,
};

pub const Event = union(enum) {
    observe_macro: struct {
        name: []const u8,
        value: ?MacroTemplate,
    },
    write_macro: struct {
        name: []const u8,
        value: ?MacroTemplate,
    },
    observe_include: struct {
        name: []const u8,
        angled: bool,
        next: bool,
        found: bool,
        from_path: []const u8,
        from_directory: ?usize,
        resolved_path: ?[]const u8,
        content_id: ?ContentId,
    },
    emit_token: struct {
        kind: lex.Kind,
        punctuator: lex.Punctuator,
        flags: TokenFlags,
        text: []const u8,
        line: u32,
        file: []const u8,
    },
    warning: struct {
        path: []const u8,
        line: u32,
        message: []const u8,
    },
};

pub const Recorder = struct {
    events: std.ArrayList(Event) = .empty,
    // NOTE: the macro names already observed or written. Only what was there before the include matters.
    seen: std.AutoHashMapUnmanaged(Id, void) = .empty,
    // NOTE: false once no capsule can come of this recording, which then stops.
    valid: bool = true,

    pub fn deinit(self: *Recorder, gpa: std.mem.Allocator) void {
        self.events.deinit(gpa);
        self.seen.deinit(gpa);
    }
};

pub const Capsule = struct {
    path: []const u8,
    events: []const Event,
};

const Expected = struct {
    size: u64,
    digest: [32]u8,
};

pub const max_expected_entries = 4096;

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
    entries: std.AutoHashMapUnmanaged(ContentId, std.ArrayListUnmanaged(*Capsule)) = .empty,
    mutex: std.Io.Mutex = .init,
    hits: usize = 0,
    misses: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Cache {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn initPersistent(
        gpa: std.mem.Allocator,
        io: std.Io,
        directory: []const u8,
    ) !Cache {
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
        var lists = self.entries.valueIterator();
        while (lists.next()) |list| list.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.expected.deinit(self.gpa);
        self.arena.deinit();
        if (self.directory) |directory| self.gpa.free(directory);
        self.* = undefined;
    }

    pub fn candidates(
        self: *Cache,
        arena: std.mem.Allocator,
        id: ContentId,
    ) ![]const *Capsule {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (!self.entries.contains(id)) try self.loadLocked(id);
        const list = self.entries.get(id) orelse return &.{};
        const result = try arena.alloc(*Capsule, list.items.len);
        @memcpy(result, list.items);
        return result;
    }

    pub fn store(
        self: *Cache,
        id: ContentId,
        path: []const u8,
        events: []const Event,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const existing = self.entries.get(id);
        if (existing) |list| {
            if (list.items.len >= max_candidates or totalEvents(list.items) + events.len > max_events) {
                self.misses += 1;
                return;
            }
        } else if (events.len > max_events) {
            self.misses += 1;
            return;
        }

        const cache_arena = self.arena.allocator();
        const owned_path = try cache_arena.dupe(u8, path);
        const owned_events = try cache_arena.alloc(Event, events.len);
        for (events, owned_events) |event, *dest| {
            dest.* = try cloneEvent(cache_arena, event);
        }
        const capsule = try cache_arena.create(Capsule);
        capsule.* = .{ .path = owned_path, .events = owned_events };

        const entry = try self.entries.getOrPut(self.gpa, id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.gpa, capsule);
        self.misses += 1;
        if (!self.read_only) self.persistLocked(id) catch {};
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

    fn loadLocked(self: *Cache, id: ContentId) !void {
        const directory = self.directory orelse return;
        const path = try storePath(self.gpa, directory, id);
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
            var name_buffer: [32 * 2 + ".igpc".len]u8 = undefined;
            const name = storeName(id, &name_buffer);
            const expected = self.expected.get(name) orelse return;
            if (data.len != expected.size) return;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            if (!std.mem.eql(u8, &digest, &expected.digest)) return;
        }

        const decoded = decodeStore(self.arena.allocator(), id, data) catch return;
        const entry = try self.entries.getOrPut(self.gpa, id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.appendSlice(self.gpa, decoded);
    }

    fn persistLocked(self: *Cache, id: ContentId) !void {
        const directory = self.directory orelse return;
        const list = self.entries.get(id) orelse return;

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        try encodePayload(self.gpa, &payload, list.items);
        if (payload.items.len > max_store_bytes - store_header_len) return;

        const entry = try self.gpa.alloc(u8, store_header_len + payload.items.len);
        defer self.gpa.free(entry);
        @memcpy(entry[0..4], store_magic);
        std.mem.writeInt(u16, entry[4..6], store_version, .little);
        @memcpy(entry[6..38], &id);
        std.mem.writeInt(u32, entry[38..42], @intCast(payload.items.len), .little);
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(&id);
        hasher.update(build_id);
        hasher.update(payload.items);
        hasher.final(entry[42..74]);
        @memcpy(entry[store_header_len..], payload.items);

        const path = try storePath(self.gpa, directory, id);
        defer self.gpa.free(path);
        const parent = directory;
        std.Io.Dir.cwd().createDirPath(self.io, parent) catch {};

        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&temp_name, ".capsule-{s}.tmp", .{nonce_hex}) catch unreachable;
        const temp_path = try std.fs.path.join(self.gpa, &.{ parent, name });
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

    pub fn stats(self: *Cache) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        var lists = self.entries.valueIterator();
        while (lists.next()) |list| count += list.items.len;
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .entries = count,
        };
    }
};

fn cloneToken(arena: std.mem.Allocator, token: TemplateToken) !TemplateToken {
    return .{
        .kind = token.kind,
        .punctuator = token.punctuator,
        .flags = token.flags,
        .text = try arena.dupe(u8, token.text),
        .line = token.line,
    };
}

fn cloneTemplate(arena: std.mem.Allocator, source: MacroTemplate) !MacroTemplate {
    const body = try arena.alloc(TemplateToken, source.body.len);
    for (source.body, body) |token, *dest| dest.* = try cloneToken(arena, token);
    const parameters = try arena.alloc([]const u8, source.parameters.len);
    for (source.parameters, parameters) |name, *dest| dest.* = try arena.dupe(u8, name);
    return .{
        .body = body,
        .parameters = parameters,
        .function_like = source.function_like,
        .variadic = source.variadic,
        .builtin = source.builtin,
    };
}

fn cloneEvent(arena: std.mem.Allocator, event: Event) !Event {
    return switch (event) {
        .observe_macro => |observation| .{ .observe_macro = .{
            .name = try arena.dupe(u8, observation.name),
            .value = if (observation.value) |value| try cloneTemplate(arena, value) else null,
        } },
        .write_macro => |write| .{ .write_macro = .{
            .name = try arena.dupe(u8, write.name),
            .value = if (write.value) |value| try cloneTemplate(arena, value) else null,
        } },
        .observe_include => |include| .{ .observe_include = .{
            .name = try arena.dupe(u8, include.name),
            .angled = include.angled,
            .next = include.next,
            .found = include.found,
            .from_path = try arena.dupe(u8, include.from_path),
            .from_directory = include.from_directory,
            .resolved_path = if (include.resolved_path) |path| try arena.dupe(u8, path) else null,
            .content_id = include.content_id,
        } },
        .emit_token => |token| .{ .emit_token = .{
            .kind = token.kind,
            .punctuator = token.punctuator,
            .flags = token.flags,
            .text = try arena.dupe(u8, token.text),
            .line = token.line,
            .file = try arena.dupe(u8, token.file),
        } },
        .warning => |warning| .{ .warning = .{
            .path = try arena.dupe(u8, warning.path),
            .line = warning.line,
            .message = try arena.dupe(u8, warning.message),
        } },
    };
}

fn totalEvents(capsules: []const *Capsule) usize {
    var total: usize = 0;
    for (capsules) |capsule| total += capsule.events.len;
    return total;
}

fn allowedDirective(name: []const u8) bool {
    return std.mem.eql(u8, name, "define") or
        std.mem.eql(u8, name, "undef") or
        std.mem.eql(u8, name, "include") or
        std.mem.eql(u8, name, "include_next") or
        std.mem.eql(u8, name, "if") or
        std.mem.eql(u8, name, "ifdef") or
        std.mem.eql(u8, name, "ifndef") or
        std.mem.eql(u8, name, "elif") or
        std.mem.eql(u8, name, "elifdef") or
        std.mem.eql(u8, name, "elifndef") or
        std.mem.eql(u8, name, "else") or
        std.mem.eql(u8, name, "endif") or
        std.mem.eql(u8, name, "warning");
}

const store_magic = "IGCP";
const store_version: u16 = 1;
const store_header_len = 74;
pub const max_store_bytes = 8 * 1024 * 1024;
const max_candidates = 64;
pub const max_events = 250_000;

const StoreError = error{ CorruptStore, StoreTooLarge, OutOfMemory };

fn storeName(id: ContentId, buffer: *[32 * 2 + ".igpc".len]u8) []const u8 {
    const hex = std.fmt.bytesToHex(id, .lower);
    return std.fmt.bufPrint(buffer, "{s}.igpc", .{hex[0..]}) catch unreachable;
}

fn storePath(gpa: std.mem.Allocator, directory: []const u8, id: ContentId) ![]u8 {
    var buffer: [32 * 2 + ".igpc".len]u8 = undefined;
    const name = storeName(id, &buffer);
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

fn putTemplate(list: *std.ArrayList(u8), gpa: std.mem.Allocator, template: ?MacroTemplate) !void {
    if (template == null) {
        try putU8(list, gpa, 0);
        return;
    }
    try putU8(list, gpa, 1);
    const value = template.?;
    try putU8(list, gpa, @intFromBool(value.function_like));
    try putU8(list, gpa, @intFromBool(value.variadic));
    try putU8(list, gpa, @intCast(@backingInt(value.builtin)));
    try putU32(list, gpa, @intCast(value.parameters.len));
    for (value.parameters) |parameter| try putString(list, gpa, parameter);
    try putU32(list, gpa, @intCast(value.body.len));
    for (value.body) |token| {
        try putU8(list, gpa, @intCast(@backingInt(token.kind)));
        try putU8(list, gpa, @intCast(@backingInt(token.punctuator)));
        try putU8(list, gpa, @bitCast(token.flags));
        try putU32(list, gpa, token.line);
        try putString(list, gpa, token.text);
    }
}

fn encodeEvent(list: *std.ArrayList(u8), gpa: std.mem.Allocator, event: Event) !void {
    switch (event) {
        .observe_macro => |observation| {
            try putU8(list, gpa, 0);
            try putString(list, gpa, observation.name);
            try putTemplate(list, gpa, observation.value);
        },
        .write_macro => |write| {
            try putU8(list, gpa, 1);
            try putString(list, gpa, write.name);
            try putTemplate(list, gpa, write.value);
        },
        .observe_include => |include| {
            try putU8(list, gpa, 2);
            try putString(list, gpa, include.name);
            try putU8(list, gpa, @intFromBool(include.angled));
            try putU8(list, gpa, @intFromBool(include.next));
            try putU8(list, gpa, @intFromBool(include.found));
            try putString(list, gpa, include.from_path);
            if (include.from_directory) |directory| {
                try putU8(list, gpa, 1);
                try putU32(list, gpa, @intCast(directory));
            } else try putU8(list, gpa, 0);
            if (include.resolved_path) |path| {
                try putU8(list, gpa, 1);
                try putString(list, gpa, path);
            } else try putU8(list, gpa, 0);
            if (include.content_id) |id| {
                try putU8(list, gpa, 1);
                try list.appendSlice(gpa, &id);
            } else try putU8(list, gpa, 0);
        },
        .emit_token => |token| {
            try putU8(list, gpa, 3);
            try putU8(list, gpa, @intCast(@backingInt(token.kind)));
            try putU8(list, gpa, @intCast(@backingInt(token.punctuator)));
            try putU8(list, gpa, @bitCast(token.flags));
            try putU32(list, gpa, token.line);
            try putString(list, gpa, token.file);
            try putString(list, gpa, token.text);
        },
        .warning => |warning| {
            try putU8(list, gpa, 4);
            try putString(list, gpa, warning.path);
            try putU32(list, gpa, warning.line);
            try putString(list, gpa, warning.message);
        },
    }
}

fn encodePayload(gpa: std.mem.Allocator, list: *std.ArrayList(u8), capsules: []const *Capsule) !void {
    if (capsules.len > max_candidates) return error.StoreTooLarge;
    try putU32(list, gpa, @intCast(capsules.len));
    var total_events: usize = 0;
    for (capsules) |capsule| {
        total_events = std.math.add(usize, total_events, capsule.events.len) catch return error.StoreTooLarge;
        if (total_events > max_events) return error.StoreTooLarge;
        try putString(list, gpa, capsule.path);
        try putU32(list, gpa, @intCast(capsule.events.len));
        for (capsule.events) |event| try encodeEvent(list, gpa, event);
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

fn readTemplate(reader: *Reader, arena: std.mem.Allocator) !?MacroTemplate {
    if (!try reader.flag()) return null;
    var value = MacroTemplate{};
    value.function_like = try reader.flag();
    value.variadic = try reader.flag();
    value.builtin = try enumFromByte(macro_mod.Builtin, try reader.byte());
    const parameter_count = try reader.readU32();
    if (parameter_count > reader.remaining() / 4) return error.CorruptStore;
    const parameters = try arena.alloc([]const u8, parameter_count);
    for (parameters) |*parameter| parameter.* = try reader.string(arena);
    const body_count = try reader.readU32();
    if (body_count > reader.remaining() / 11) return error.CorruptStore;
    const body = try arena.alloc(TemplateToken, body_count);
    for (body) |*token| {
        token.* = .{
            .kind = try enumFromByte(lex.Kind, try reader.byte()),
            .punctuator = try enumFromByte(lex.Punctuator, try reader.byte()),
            .flags = @bitCast(try reader.byte()),
            .line = try reader.readU32(),
            .text = try reader.string(arena),
        };
    }
    value.parameters = parameters;
    value.body = body;
    return value;
}

fn readEvent(reader: *Reader, arena: std.mem.Allocator) !Event {
    return switch (try reader.byte()) {
        0 => .{ .observe_macro = .{
            .name = try reader.string(arena),
            .value = try readTemplate(reader, arena),
        } },
        1 => .{ .write_macro = .{
            .name = try reader.string(arena),
            .value = try readTemplate(reader, arena),
        } },
        2 => blk: {
            const name = try reader.string(arena);
            const angled = try reader.flag();
            const next_search = try reader.flag();
            const found = try reader.flag();
            const from_path = try reader.string(arena);
            const from_directory: ?usize = if (try reader.flag()) try reader.readU32() else null;
            const resolved_path: ?[]const u8 = if (try reader.flag()) try reader.string(arena) else null;
            const content_id: ?ContentId = if (try reader.flag()) blk_id: {
                var parsed: ContentId = undefined;
                @memcpy(&parsed, try reader.take(32));
                break :blk_id parsed;
            } else null;
            break :blk .{ .observe_include = .{
                .name = name,
                .angled = angled,
                .next = next_search,
                .found = found,
                .from_path = from_path,
                .from_directory = from_directory,
                .resolved_path = resolved_path,
                .content_id = content_id,
            } };
        },
        3 => .{ .emit_token = .{
            .kind = try enumFromByte(lex.Kind, try reader.byte()),
            .punctuator = try enumFromByte(lex.Punctuator, try reader.byte()),
            .flags = @bitCast(try reader.byte()),
            .line = try reader.readU32(),
            .file = try reader.string(arena),
            .text = try reader.string(arena),
        } },
        4 => .{ .warning = .{
            .path = try reader.string(arena),
            .line = try reader.readU32(),
            .message = try reader.string(arena),
        } },
        else => error.CorruptStore,
    };
}

fn decodeStore(
    arena: std.mem.Allocator,
    id: ContentId,
    data: []const u8,
) StoreError![]const *Capsule {
    if (data.len < store_header_len or !std.mem.eql(u8, data[0..4], store_magic)) return error.CorruptStore;
    if (std.mem.readInt(u16, data[4..6], .little) != store_version) return error.CorruptStore;
    if (!std.mem.eql(u8, data[6..38], &id)) return error.CorruptStore;
    const payload_len = std.mem.readInt(u32, data[38..42], .little);
    if (payload_len != data.len - store_header_len) return error.CorruptStore;
    const payload = data[store_header_len..];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&id);
    hasher.update(build_id);
    hasher.update(payload);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    if (!std.mem.eql(u8, data[42..74], &digest)) return error.CorruptStore;

    var reader = Reader{ .data = payload };
    const count = try reader.readU32();
    if (count > max_candidates or count > reader.remaining() / 8) return error.CorruptStore;
    const result = try arena.alloc(*Capsule, count);
    var total_events: usize = 0;
    for (result) |*capsule_ptr| {
        const path = try reader.string(arena);
        const event_count = try reader.readU32();
        if (event_count > reader.remaining() / 2) return error.CorruptStore;
        total_events = std.math.add(usize, total_events, event_count) catch return error.CorruptStore;
        if (total_events > max_events) return error.CorruptStore;
        const events = try arena.alloc(Event, event_count);
        for (events) |*event| event.* = try readEvent(&reader, arena);
        const capsule = try arena.create(Capsule);
        capsule.* = .{ .path = path, .events = events };
        capsule_ptr.* = capsule;
    }
    if (reader.index != payload.len) return error.CorruptStore;
    return result;
}

pub fn tokenForbidden(text: []const u8) bool {
    return std.mem.eql(u8, text, "_Pragma") or
        std.mem.eql(u8, text, "__COUNTER__") or
        std.mem.eql(u8, text, "__DATE__") or
        std.mem.eql(u8, text, "__TIME__") or
        std.mem.eql(u8, text, "__TIMESTAMP__") or
        std.mem.startsWith(u8, text, "__has_attribute") or
        std.mem.startsWith(u8, text, "__has_builtin") or
        std.mem.startsWith(u8, text, "__has_embed");
}

pub fn templateHasForbiddenBuiltin(template: MacroTemplate) bool {
    if (template.builtin != .none and template.builtin != .line and template.builtin != .file) return true;
    for (template.body) |token| {
        if (tokenForbidden(token.text)) return true;
    }
    return false;
}

// NOTE: emitted tokens and nested includes are replayed; unsupported directives fall back to ordinary processing.
pub fn eligible(tokens: []const Token) bool {
    var index: usize = 0;
    while (index < tokens.len) {
        if (tokens[index].flags.starts_line and tokens[index].is(.hash)) {
            index += 1;
            if (index < tokens.len and !tokens[index].flags.starts_line) {
                if (!allowedDirective(tokens[index].text)) return false;
                index += 1;
                while (index < tokens.len and !tokens[index].flags.starts_line) : (index += 1) {
                    if (tokenForbidden(tokens[index].text)) return false;
                }
            }
            continue;
        }
        while (index < tokens.len) {
            if (tokenForbidden(tokens[index].text)) return false;
            index += 1;
            if (index < tokens.len and tokens[index].flags.starts_line) break;
        }
    }
    return true;
}
