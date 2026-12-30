const std = @import("std");
const crucible = @import("crucible");

pub const Dependency = struct {
    path: []const u8,
    digest: [32]u8,
};

pub const Entry = struct {
    object: []const u8,
    dependencies: []const Dependency,
    probes: []const crucible.IncludeProbe,
    warnings: []const crucible.Warning,
};

pub const Limits = struct {
    max_entry_bytes: usize = 64 * 1024 * 1024,
    max_entries: usize = 256,
    max_total_bytes: u64 = 128 * 1024 * 1024,
};

pub const Stats = struct {
    hits: usize,
    misses: usize,
    entries: usize,
    bytes: u64,
};

const store_magic = "IGSS";
const store_version: u16 = 2;
const store_header_len = 74;
const max_dependencies = 16 * 1024;
const max_probes = 64 * 1024;
const max_warnings = 64 * 1024;
const max_dependency_bytes = 64 * 1024 * 1024;
const StoreError = error{ CorruptStore, StoreTooLarge, OutOfMemory };

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    limits: Limits,
    mutex: std.Io.Mutex = .init,
    hits: std.atomic.Value(usize),
    misses: std.atomic.Value(usize),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, directory: []const u8) !Store {
        return initWithLimits(gpa, io, directory, .{});
    }

    pub fn initWithLimits(
        gpa: std.mem.Allocator,
        io: std.Io,
        directory: []const u8,
        limits: Limits,
    ) !Store {
        const owned = try gpa.dupe(u8, directory);
        errdefer gpa.free(owned);
        std.Io.Dir.cwd().createDirPath(io, directory) catch {};
        return .{
            .gpa = gpa,
            .io = io,
            .directory = owned,
            .limits = limits,
            .hits = .init(0),
            .misses = .init(0),
        };
    }

    pub fn deinit(self: *Store) void {
        self.gpa.free(self.directory);
        self.* = undefined;
    }

    pub fn recordHit(self: *Store) void {
        _ = self.hits.fetchAdd(1, .monotonic);
    }

    pub fn recordMiss(self: *Store) void {
        _ = self.misses.fetchAdd(1, .monotonic);
    }

    pub fn load(self: *Store, arena: std.mem.Allocator, key: [32]u8) !?Entry {
        var name_buffer: [80]u8 = undefined;
        const name = entryName(key, &name_buffer);
        const path = try std.fs.path.join(self.gpa, &.{ self.directory, name });
        defer self.gpa.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.gpa,
            .limited(self.limits.max_entry_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer self.gpa.free(data);
        return decodeEntry(arena, key, data) catch return null;
    }

    pub fn store(
        self: *Store,
        key: [32]u8,
        object: []const u8,
        dependencies: []const Dependency,
        probes: []const crucible.IncludeProbe,
        warnings: []const crucible.Warning,
    ) !void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        encodePayload(self.gpa, &payload, object, dependencies, probes, warnings) catch |err| switch (err) {
            error.StoreTooLarge => return,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const total = store_header_len + payload.items.len;
        if (total > self.limits.max_entry_bytes or total > self.limits.max_total_bytes) return;

        const entry = try self.gpa.alloc(u8, total);
        defer self.gpa.free(entry);
        @memcpy(entry[0..4], store_magic);
        std.mem.writeInt(u16, entry[4..6], store_version, .little);
        @memcpy(entry[6..38], &key);
        std.mem.writeInt(u32, entry[38..42], @intCast(payload.items.len), .little);
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(&key);
        hasher.update(payload.items);
        hasher.final(entry[42..74]);
        @memcpy(entry[store_header_len..], payload.items);

        var name_buffer: [80]u8 = undefined;
        const name = entryName(key, &name_buffer);
        const path = try std.fs.path.join(self.gpa, &.{ self.directory, name });
        defer self.gpa.free(path);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.Io.Dir.cwd().createDirPath(self.io, self.directory) catch {};
        try self.writeAtomic(path, entry);
        self.pruneLocked(name);
    }

    fn writeAtomic(self: *Store, path: []const u8, bytes: []const u8) !void {
        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
        var temp_name: [40]u8 = undefined;
        const name = std.fmt.bufPrint(&temp_name, ".session-{s}.tmp", .{nonce_hex}) catch unreachable;
        const temp_path = try std.fs.path.join(self.gpa, &.{ self.directory, name });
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
        var dir = std.Io.Dir.cwd().openDir(self.io, self.directory, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var infos: std.ArrayList(FileInfo) = .empty;
        defer {
            for (infos.items) |info| self.gpa.free(info.name);
            infos.deinit(self.gpa);
        }
        var total: u64 = 0;
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch return) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".igs")) continue;
            const stat = dir.statFile(self.io, entry.name, .{}) catch continue;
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
        if (infos.items.len <= self.limits.max_entries and total <= self.limits.max_total_bytes) return;
        std.mem.sort(FileInfo, infos.items, {}, olderThan);
        var count = infos.items.len;
        for (infos.items) |info| {
            if (count <= self.limits.max_entries and total <= self.limits.max_total_bytes) break;
            if (std.mem.eql(u8, info.name, current_name)) continue;
            dir.deleteFile(self.io, info.name) catch continue;
            count -= 1;
            total -= info.size;
        }
    }

    pub fn stats(self: *Store) Stats {
        var entries: usize = 0;
        var bytes: u64 = 0;
        if (std.Io.Dir.cwd().openDir(self.io, self.directory, .{ .iterate = true })) |open| {
            var dir = open;
            defer dir.close(self.io);
            var iterator = dir.iterate();
            while (iterator.next(self.io) catch null) |entry| {
                if (!std.mem.endsWith(u8, entry.name, ".igs")) continue;
                const stat = dir.statFile(self.io, entry.name, .{}) catch continue;
                entries += 1;
                bytes += stat.size;
            }
        } else |_| {}
        return .{
            .hits = self.hits.load(.acquire),
            .misses = self.misses.load(.acquire),
            .entries = entries,
            .bytes = bytes,
        };
    }
};

fn olderThan(_: void, a: Store.FileInfo, b: Store.FileInfo) bool {
    if (a.mtime != b.mtime) return a.mtime < b.mtime;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn entryName(key: [32]u8, buffer: *[80]u8) []const u8 {
    const hex = std.fmt.bytesToHex(key, .lower);
    return std.fmt.bufPrint(buffer, "{s}.igs", .{hex[0..]}) catch unreachable;
}

fn hashBytes(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    hasher.update(&length);
    hasher.update(bytes);
}

pub fn entryKey(
    source_path: []const u8,
    source: []const u8,
    options: crucible.Options,
    settings: crucible.Settings,
) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("crucible.session.tu.v1");
    hasher.update(crucible.build_id);
    hashBytes(&hasher, source_path);
    hashBytes(&hasher, source);
    hashBytes(&hasher, options.predefines);
    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, options.directories.len, .little);
    hasher.update(&count);
    for (options.directories) |directory| hashBytes(&hasher, directory);
    std.mem.writeInt(u64, &count, options.quote_directories.len, .little);
    hasher.update(&count);
    for (options.quote_directories) |directory| hashBytes(&hasher, directory);
    hasher.update(&.{
        settings.optimization,
        @intFromBool(settings.optimize_size),
        @intFromBool(settings.pic),
        @intFromBool(settings.keep_frame_pointer),
        @intFromBool(settings.stack_protector),
        @intFromBool(settings.cet),
        @intFromBool(settings.debug),
        @intFromBool(settings.check_overflow),
        @intFromBool(settings.check_bounds),
        @intFromBool(settings.check_null),
        @intFromBool(settings.c89),
        @intFromBool(settings.wrap_signed),
        @intFromBool(settings.strict_aliasing),
        @backingInt(settings.sse),
        @backingInt(settings.visibility),
        @intFromBool(settings.warnings_are_errors),
        @intFromBool(settings.avx2),
    });
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn collectDependencies(
    arena: std.mem.Allocator,
    io: std.Io,
    includes: []const []const u8,
) !?[]const Dependency {
    if (includes.len == 0) return &.{};
    const sorted = try arena.dupe([]const u8, includes);
    std.mem.sort([]const u8, sorted, {}, stringLessThan);
    var unique: usize = 0;
    for (sorted) |path| {
        if (unique > 0 and std.mem.eql(u8, sorted[unique - 1], path)) continue;
        sorted[unique] = path;
        unique += 1;
    }
    const result = try arena.alloc(Dependency, unique);
    for (sorted[0..unique], result) |path, *dep| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_dependency_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        dep.* = .{ .path = path, .digest = digest };
    }
    return result;
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn validate(
    arena: std.mem.Allocator,
    io: std.Io,
    entry: Entry,
    options: crucible.Options,
) !bool {
    for (entry.dependencies) |dep| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, dep.path, arena, .limited(max_dependency_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &dep.digest)) return false;
    }
    for (entry.probes) |probe| {
        const resolved = try resolveProbe(arena, io, options, probe);
        if ((resolved != null) != probe.found) return false;
        if (resolved) |path| {
            if (probe.resolved_path == null or !std.mem.eql(u8, path, probe.resolved_path.?)) return false;
        } else if (probe.resolved_path != null) {
            return false;
        }
    }
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn resolveProbe(
    arena: std.mem.Allocator,
    io: std.Io,
    options: crucible.Options,
    probe: crucible.IncludeProbe,
) !?[]const u8 {
    if (std.fs.path.isAbsolute(probe.name)) {
        return if (fileExists(io, probe.name)) probe.name else null;
    }
    var from: usize = 0;
    if (probe.next) {
        if (probe.from_directory) |directory| from = directory + 1;
    } else if (!probe.angled) {
        const folder = std.fs.path.dirname(probe.from_path) orelse ".";
        const path = try std.fs.path.join(arena, &.{ folder, probe.name });
        if (fileExists(io, path)) return path;
        for (options.quote_directories) |directory| {
            const quoted = try std.fs.path.join(arena, &.{ directory, probe.name });
            if (fileExists(io, quoted)) return quoted;
        }
    }
    if (from <= options.directories.len) {
        for (options.directories[from..]) |directory| {
            const path = try std.fs.path.join(arena, &.{ directory, probe.name });
            if (fileExists(io, path)) return path;
        }
    }
    return null;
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

fn encodePayload(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    object: []const u8,
    dependencies: []const Dependency,
    probes: []const crucible.IncludeProbe,
    warnings: []const crucible.Warning,
) !void {
    if (warnings.len > max_warnings) return error.StoreTooLarge;
    if (object.len > std.math.maxInt(u32) or dependencies.len > max_dependencies or probes.len > max_probes) {
        return error.StoreTooLarge;
    }
    try putString(list, gpa, object);
    try putU32(list, gpa, @intCast(dependencies.len));
    for (dependencies) |dep| {
        try putString(list, gpa, dep.path);
        try list.appendSlice(gpa, &dep.digest);
    }
    try putU32(list, gpa, @intCast(probes.len));
    for (probes) |probe| {
        try putString(list, gpa, probe.name);
        var flags: u8 = 0;
        if (probe.angled) flags |= 1;
        if (probe.next) flags |= 2;
        if (probe.found) flags |= 4;
        try putU8(list, gpa, flags);
        try putString(list, gpa, probe.from_path);
        if (probe.from_directory) |directory| {
            try putU8(list, gpa, 1);
            try putU32(list, gpa, @intCast(directory));
        } else {
            try putU8(list, gpa, 0);
        }
        if (probe.resolved_path) |path| {
            try putU8(list, gpa, 1);
            try putString(list, gpa, path);
        } else {
            try putU8(list, gpa, 0);
        }
    }
    try putU32(list, gpa, @intCast(warnings.len));
    for (warnings) |warning| {
        try putString(list, gpa, warning.path);
        try putU32(list, gpa, @intCast(warning.line));
        try putString(list, gpa, warning.message);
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

fn decodeEntry(arena: std.mem.Allocator, key: [32]u8, data: []const u8) StoreError!Entry {
    if (data.len < store_header_len or !std.mem.eql(u8, data[0..4], store_magic)) return error.CorruptStore;
    if (std.mem.readInt(u16, data[4..6], .little) != store_version) return error.CorruptStore;
    if (!std.mem.eql(u8, data[6..38], &key)) return error.CorruptStore;
    const payload_len = std.mem.readInt(u32, data[38..42], .little);
    if (payload_len != data.len - store_header_len) return error.CorruptStore;
    const payload = data[store_header_len..];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&key);
    hasher.update(payload);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    if (!std.mem.eql(u8, data[42..74], &digest)) return error.CorruptStore;

    var reader = Reader{ .data = payload };
    const object = try reader.string(arena);
    const dependency_count = try reader.readU32();
    if (dependency_count > max_dependencies or dependency_count > reader.remaining() / 36) return error.CorruptStore;
    const dependencies = try arena.alloc(Dependency, dependency_count);
    for (dependencies) |*dep| {
        const path = try reader.string(arena);
        var dependency_digest: [32]u8 = undefined;
        @memcpy(&dependency_digest, try reader.take(32));
        dep.* = .{ .path = path, .digest = dependency_digest };
    }
    const probe_count = try reader.readU32();
    if (probe_count > max_probes or probe_count > reader.remaining() / 11) return error.CorruptStore;
    const probes = try arena.alloc(crucible.IncludeProbe, probe_count);
    for (probes) |*probe| {
        const name = try reader.string(arena);
        const flags = try reader.byte();
        const from_path = try reader.string(arena);
        const from_directory: ?usize = if (try reader.flag()) try reader.readU32() else null;
        const resolved_path: ?[]const u8 = if (try reader.flag()) try reader.string(arena) else null;
        probe.* = .{
            .name = name,
            .angled = flags & 1 != 0,
            .next = flags & 2 != 0,
            .found = flags & 4 != 0,
            .from_path = from_path,
            .from_directory = from_directory,
            .resolved_path = resolved_path,
        };
    }
    const warning_count = try reader.readU32();
    if (warning_count > max_warnings or warning_count > reader.remaining() / 12) return error.CorruptStore;
    const warnings = try arena.alloc(crucible.Warning, warning_count);
    for (warnings) |*warning| {
        const path = try reader.string(arena);
        const line = try reader.readU32();
        warning.* = .{ .path = path, .line = line, .message = try reader.string(arena) };
    }
    if (reader.index != payload.len) return error.CorruptStore;
    return .{ .object = object, .dependencies = dependencies, .probes = probes, .warnings = warnings };
}
