const std = @import("std");
const build_id = @import("build_id").hash;
const compile = @import("compile.zig");
const query_mod = @import("query.zig");

pub const Kind = query_mod.Kind;
pub const Warning = compile.Warning;
pub const IncludeProbe = compile.IncludeProbe;

pub const Dependency = struct {
    path: []const u8,
    digest: [32]u8,
};

pub const Limits = struct {
    max_entries: usize = 256,
    max_bytes: usize = 64 * 1024 * 1024,
};

const store_magic = "IGQC";
const store_version: u16 = 1;
const header_len = 74;
const StoreError = error{ CorruptEntry, StoreTooLarge };

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    fingerprint: [32]u8,
    path: []const u8,
    kind: Kind,
    data: ?[]const u8 = null,
    failed: bool = false,
    failed_path: []const u8 = "",
    failed_line: u32 = 0,
    failed_message: []const u8 = "",
    warnings: []const Warning = &.{},
    includes: []const []const u8 = &.{},
    probes: []const IncludeProbe = &.{},
    dependencies: []const Dependency = &.{},
    bytes: usize = 0,

    pub fn init(backing: std.mem.Allocator, fingerprint: [32]u8, path: []const u8, kind: Kind) !Entry {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const owned = try arena.allocator().dupe(u8, path);
        return .{
            .arena = arena,
            .fingerprint = fingerprint,
            .path = owned,
            .kind = kind,
        };
    }

    pub fn deinit(self: *Entry) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Entry) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn measure(self: *const Entry) usize {
        var used: usize = self.path.len + @sizeOf(Entry);
        if (self.data) |data| used += data.len;
        used += self.failed_path.len + self.failed_message.len;
        for (self.warnings) |warning| used += warning.path.len + warning.message.len + @sizeOf(Warning);
        for (self.includes) |include| used += include.len;
        for (self.probes) |probe| {
            used += probe.name.len + probe.from_path.len + @sizeOf(IncludeProbe);
            if (probe.resolved_path) |resolved| used += resolved.len;
        }
        for (self.dependencies) |dependency| used += dependency.path.len + @sizeOf(Dependency);
        return used;
    }
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    limits: Limits,
    mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, directory: []const u8, limits: Limits) !Store {
        const owned = try gpa.dupe(u8, directory);
        errdefer gpa.free(owned);
        var result = Store{
            .gpa = gpa,
            .io = io,
            .directory = owned,
            .limits = limits,
        };
        std.Io.Dir.cwd().createDirPath(io, directory) catch {};
        result.pruneLocked("");
        return result;
    }

    pub fn deinit(self: *Store) void {
        self.gpa.free(self.directory);
        self.* = undefined;
    }

    pub fn load(self: *Store, key: [32]u8) !?Entry {
        var name_buffer: [80]u8 = undefined;
        const name = entryName(key, &name_buffer);
        const path = try std.fs.path.join(self.gpa, &.{ self.directory, name });
        defer self.gpa.free(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const data = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.gpa,
            .limited(self.limits.max_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
                return null;
            },
        };
        defer self.gpa.free(data);
        return decode(self.gpa, key, data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
                return null;
            },
        };
    }

    pub fn store(self: *Store, entry: *const Entry) !void {
        if (self.limits.max_entries == 0) return;
        const encoded = encode(self.gpa, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer self.gpa.free(encoded);
        if (encoded.len > self.limits.max_bytes) return;
        var name_buffer: [80]u8 = undefined;
        const name = entryName(entry.fingerprint, &name_buffer);
        const path = try std.fs.path.join(self.gpa, &.{ self.directory, name });
        defer self.gpa.free(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.writeAtomicLocked(path, encoded) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        self.pruneLocked(name);
    }

    pub fn remove(self: *Store, key: [32]u8) void {
        var name_buffer: [80]u8 = undefined;
        const name = entryName(key, &name_buffer);
        const path = std.fs.path.join(self.gpa, &.{ self.directory, name }) catch return;
        defer self.gpa.free(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
    }

    fn writeAtomicLocked(self: *Store, path: []const u8, bytes: []const u8) !void {
        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name_buffer: [48]u8 = undefined;
        const temp_name = std.fmt.bufPrint(&temp_name_buffer, ".query-{s}.tmp", .{nonce_hex[0..]}) catch unreachable;
        const temp_path = try std.fs.path.join(self.gpa, &.{ self.directory, temp_name });
        defer self.gpa.free(temp_path);

        const cwd = std.Io.Dir.cwd();
        const file = try cwd.createFile(self.io, temp_path, .{ .exclusive = true });
        file.writeStreamingAll(self.io, bytes) catch |err| {
            file.close(self.io);
            cwd.deleteFile(self.io, temp_path) catch {};
            return err;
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

    const FileInfo = struct {
        name: []u8,
        size: u64,
        mtime: i96,
    };

    fn pruneLocked(self: *Store, current_name: []const u8) void {
        if (self.limits.max_entries == 0 or self.limits.max_bytes == 0) {
            var directory = std.Io.Dir.cwd().openDir(self.io, self.directory, .{ .iterate = true }) catch return;
            defer directory.close(self.io);
            var iterator = directory.iterate();
            while (iterator.next(self.io) catch return) |entry| {
                if (std.mem.endsWith(u8, entry.name, ".igqc")) directory.deleteFile(self.io, entry.name) catch {};
            }
            return;
        }
        var directory = std.Io.Dir.cwd().openDir(self.io, self.directory, .{ .iterate = true }) catch return;
        defer directory.close(self.io);
        var infos: std.ArrayList(FileInfo) = .empty;
        defer {
            for (infos.items) |info| self.gpa.free(info.name);
            infos.deinit(self.gpa);
        }
        var total: u64 = 0;
        var iterator = directory.iterate();
        while (iterator.next(self.io) catch return) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".igqc")) continue;
            const stat = directory.statFile(self.io, entry.name, .{}) catch continue;
            const owned = self.gpa.dupe(u8, entry.name) catch continue;
            infos.append(self.gpa, .{
                .name = owned,
                .size = stat.size,
                .mtime = stat.mtime.nanoseconds,
            }) catch {
                self.gpa.free(owned);
                continue;
            };
            total += stat.size;
        }
        if (infos.items.len <= self.limits.max_entries and total <= self.limits.max_bytes) return;
        std.mem.sort(FileInfo, infos.items, {}, olderThan);
        var count = infos.items.len;
        for (infos.items) |info| {
            if (count <= self.limits.max_entries and total <= self.limits.max_bytes) break;
            if (std.mem.eql(u8, info.name, current_name)) continue;
            directory.deleteFile(self.io, info.name) catch continue;
            count -= 1;
            total = if (info.size <= total) total - info.size else 0;
        }
    }
};

fn olderThan(_: void, a: Store.FileInfo, b: Store.FileInfo) bool {
    if (a.mtime != b.mtime) return a.mtime < b.mtime;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn entryName(key: [32]u8, buffer: *[80]u8) []const u8 {
    const hex = std.fmt.bytesToHex(key, .lower);
    return std.fmt.bufPrint(buffer, "{s}.igqc", .{hex[0..]}) catch unreachable;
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

fn putCount(list: *std.ArrayList(u8), gpa: std.mem.Allocator, count: usize) !void {
    const value = std.math.cast(u32, count) orelse return error.StoreTooLarge;
    try putU32(list, gpa, value);
}

fn encode(gpa: std.mem.Allocator, entry: *const Entry) (std.mem.Allocator.Error || StoreError)![]u8 {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try putU8(&payload, gpa, @backingInt(entry.kind));
    try putString(&payload, gpa, entry.path);
    if (entry.failed) {
        try putU8(&payload, gpa, 1);
        try putString(&payload, gpa, entry.failed_path);
        try putU32(&payload, gpa, entry.failed_line);
        try putString(&payload, gpa, entry.failed_message);
    } else {
        try putU8(&payload, gpa, 0);
        try putString(&payload, gpa, entry.data orelse "");
    }
    try putCount(&payload, gpa, entry.warnings.len);
    for (entry.warnings) |warning| {
        try putString(&payload, gpa, warning.path);
        try putU32(&payload, gpa, warning.line);
        try putString(&payload, gpa, warning.message);
    }
    try putCount(&payload, gpa, entry.includes.len);
    for (entry.includes) |include| try putString(&payload, gpa, include);
    try putCount(&payload, gpa, entry.probes.len);
    for (entry.probes) |probe| {
        var flags: u8 = 0;
        if (probe.angled) flags |= 1;
        if (probe.next) flags |= 2;
        if (probe.found) flags |= 4;
        try putU8(&payload, gpa, flags);
        try putString(&payload, gpa, probe.name);
        try putString(&payload, gpa, probe.from_path);
        if (probe.from_directory) |directory| {
            const index = std.math.cast(u32, directory) orelse return error.StoreTooLarge;
            try putU8(&payload, gpa, 1);
            try putU32(&payload, gpa, index);
        } else {
            try putU8(&payload, gpa, 0);
        }
        if (probe.resolved_path) |resolved| {
            try putU8(&payload, gpa, 1);
            try putString(&payload, gpa, resolved);
        } else {
            try putU8(&payload, gpa, 0);
        }
    }
    try putCount(&payload, gpa, entry.dependencies.len);
    for (entry.dependencies) |dependency| {
        try putString(&payload, gpa, dependency.path);
        try payload.appendSlice(gpa, &dependency.digest);
    }
    if (payload.items.len > std.math.maxInt(u32)) return error.StoreTooLarge;
    const total = header_len + payload.items.len;
    const output = try gpa.alloc(u8, total);
    errdefer gpa.free(output);
    @memcpy(output[0..4], store_magic);
    std.mem.writeInt(u16, output[4..6], store_version, .little);
    @memcpy(output[6..38], &entry.fingerprint);
    std.mem.writeInt(u32, output[38..42], @intCast(payload.items.len), .little);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&entry.fingerprint);
    hasher.update(build_id);
    hasher.update(payload.items);
    hasher.final(output[42..74]);
    @memcpy(output[header_len..], payload.items);
    return output;
}

const Reader = struct {
    data: []const u8,
    index: usize = 0,

    fn remaining(self: *const Reader) usize {
        return self.data.len - self.index;
    }

    fn take(self: *Reader, count: usize) StoreError![]const u8 {
        if (count > self.remaining()) return error.CorruptEntry;
        const result = self.data[self.index..][0..count];
        self.index += count;
        return result;
    }

    fn byte(self: *Reader) StoreError!u8 {
        return (try self.take(1))[0];
    }

    fn readU32(self: *Reader) StoreError!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn stringSlice(self: *Reader) StoreError![]const u8 {
        const length: usize = @intCast(try self.readU32());
        return self.take(length);
    }
};

fn decode(gpa: std.mem.Allocator, key: [32]u8, data: []const u8) !Entry {
    if (data.len < header_len) return error.CorruptEntry;
    if (!std.mem.eql(u8, data[0..4], store_magic)) return error.CorruptEntry;
    if (std.mem.readInt(u16, data[4..6], .little) != store_version) return error.CorruptEntry;
    if (!std.mem.eql(u8, data[6..38], &key)) return error.CorruptEntry;
    const payload_len = std.mem.readInt(u32, data[38..42], .little);
    if (payload_len != data.len - header_len) return error.CorruptEntry;
    const payload = data[header_len..];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&key);
    hasher.update(build_id);
    hasher.update(payload);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    if (!std.mem.eql(u8, data[42..74], &digest)) return error.CorruptEntry;

    var reader = Reader{ .data = payload };
    const kind: Kind = switch (try reader.byte()) {
        0 => .tokens,
        1 => .ast,
        else => return error.CorruptEntry,
    };
    const path = try reader.stringSlice();
    var entry = try Entry.init(gpa, key, path, kind);
    errdefer entry.deinit();
    const arena = entry.allocator();
    switch (try reader.byte()) {
        0 => entry.data = try dupeText(arena, try reader.stringSlice()),
        1 => {
            entry.failed = true;
            entry.failed_path = try dupeText(arena, try reader.stringSlice());
            entry.failed_line = try reader.readU32();
            entry.failed_message = try dupeText(arena, try reader.stringSlice());
        },
        else => return error.CorruptEntry,
    }

    const warning_count: usize = @intCast(try reader.readU32());
    if (warning_count > reader.remaining() / 12) return error.CorruptEntry;
    if (warning_count > 0) {
        const warnings = try arena.alloc(Warning, warning_count);
        for (warnings) |*warning| {
            const warning_path = try reader.stringSlice();
            const line = try reader.readU32();
            const message = try reader.stringSlice();
            warning.* = .{
                .path = try dupeText(arena, warning_path),
                .line = line,
                .message = try dupeText(arena, message),
            };
        }
        entry.warnings = warnings;
    }

    const include_count: usize = @intCast(try reader.readU32());
    if (include_count > reader.remaining() / 4) return error.CorruptEntry;
    if (include_count > 0) {
        const includes = try arena.alloc([]const u8, include_count);
        for (includes) |*include| include.* = try dupeText(arena, try reader.stringSlice());
        entry.includes = includes;
    }

    const probe_count: usize = @intCast(try reader.readU32());
    if (probe_count > reader.remaining() / 11) return error.CorruptEntry;
    if (probe_count > 0) {
        const probes = try arena.alloc(IncludeProbe, probe_count);
        for (probes) |*probe| {
            const flags = try reader.byte();
            if (flags & ~@as(u8, 7) != 0) return error.CorruptEntry;
            const name = try reader.stringSlice();
            const from_path = try reader.stringSlice();
            const has_directory = try reader.byte();
            if (has_directory > 1) return error.CorruptEntry;
            const from_directory: ?usize = if (has_directory == 1) try reader.readU32() else null;
            const has_resolved = try reader.byte();
            if (has_resolved > 1) return error.CorruptEntry;
            const resolved_path: ?[]const u8 = if (has_resolved == 1)
                try dupeText(arena, try reader.stringSlice())
            else
                null;
            probe.* = .{
                .name = try dupeText(arena, name),
                .angled = flags & 1 != 0,
                .next = flags & 2 != 0,
                .found = flags & 4 != 0,
                .from_path = try dupeText(arena, from_path),
                .from_directory = from_directory,
                .resolved_path = resolved_path,
            };
        }
        entry.probes = probes;
    }

    const dependency_count: usize = @intCast(try reader.readU32());
    if (dependency_count > reader.remaining() / 36) return error.CorruptEntry;
    if (dependency_count > 0) {
        const dependencies = try arena.alloc(Dependency, dependency_count);
        for (dependencies) |*dependency| {
            const dependency_path = try reader.stringSlice();
            var dependency_digest: [32]u8 = undefined;
            @memcpy(&dependency_digest, try reader.take(32));
            dependency.* = .{
                .path = try dupeText(arena, dependency_path),
                .digest = dependency_digest,
            };
        }
        entry.dependencies = dependencies;
    }
    if (reader.index != payload.len) return error.CorruptEntry;
    entry.bytes = entry.measure();
    return entry;
}

fn dupeText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return "";
    return arena.dupe(u8, text);
}
