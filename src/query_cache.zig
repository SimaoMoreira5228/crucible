const std = @import("std");
const compile = @import("compile.zig");
const query_mod = @import("query.zig");
const query_store = @import("query_store.zig");

const Kind = query_mod.Kind;
const Options = @import("pp/preprocessor.zig").Options;
const Settings = compile.Settings;
const QueryResult = query_mod.QueryResult;
const Diagnostic = compile.Diagnostic;
const Warning = compile.Warning;
const IncludeProbe = compile.IncludeProbe;
const Entry = query_store.Entry;
const Dependency = query_store.Dependency;

pub const Limits = struct {
    max_entries: usize = 64,
    max_bytes: usize = 16 * 1024 * 1024,
};

pub const Stats = struct {
    hits: usize,
    misses: usize,
    invalidations: usize,
    evictions: usize,
    entries: usize,
    bytes: usize,
};

const max_dependency_bytes = 64 * 1024 * 1024;

pub const Cache = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    limits: Limits,
    disk: ?query_store.Store = null,
    entries: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,
    hits: usize = 0,
    misses: usize = 0,
    invalidations: usize = 0,
    evictions: usize = 0,
    mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, limits: Limits) Cache {
        return .{ .gpa = gpa, .io = io, .limits = limits };
    }

    pub fn initPersistent(
        gpa: std.mem.Allocator,
        io: std.Io,
        limits: Limits,
        directory: []const u8,
        disk_limits: query_store.Limits,
    ) !Cache {
        return .{
            .gpa = gpa,
            .io = io,
            .limits = limits,
            .disk = try query_store.Store.init(gpa, io, directory, disk_limits),
        };
    }

    pub fn deinit(self: *Cache) void {
        if (self.disk) |*disk| disk.deinit();
        for (self.entries.items) |*entry| entry.deinit();
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn stats(self: *Cache) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .invalidations = self.invalidations,
            .evictions = self.evictions,
            .entries = self.entries.items.len,
            .bytes = self.bytes,
        };
    }

    pub fn query(
        self: *Cache,
        arena: std.mem.Allocator,
        path: []const u8,
        source: []const u8,
        preprocessor_options: Options,
        settings: Settings,
        kind: Kind,
    ) !QueryResult {
        if (settings.cancel) |cancel| try cancel.check();
        const fingerprint = fingerprintOf(path, source, preprocessor_options, settings, kind);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (try self.lookupLocked(arena, path, kind, fingerprint, preprocessor_options, settings)) |result| {
                return result;
            }
        }
        if (self.disk) |*disk| {
            if (try disk.load(fingerprint)) |loaded_value| {
                var loaded = loaded_value;
                var owned = true;
                defer if (owned) loaded.deinit();
                const usable = loaded.kind == kind and std.mem.eql(u8, loaded.path, path) and
                    try self.validateEntry(&loaded, preprocessor_options);
                if (usable) {
                    if (settings.cancel) |cancel| try cancel.check();
                    const result = try resultFromEntry(arena, settings, &loaded);
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    self.hits += 1;
                    if (self.limits.max_entries > 0 and loaded.bytes <= self.limits.max_bytes) {
                        while (self.entries.items.len > 0 and
                            (self.entries.items.len >= self.limits.max_entries or
                                self.bytes + loaded.bytes > self.limits.max_bytes))
                        {
                            self.evictIndexLocked(0);
                        }
                        try self.entries.append(self.gpa, loaded);
                        self.bytes += loaded.bytes;
                        owned = false;
                    }
                    return result;
                }
                disk.remove(fingerprint);
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.invalidations += 1;
            }
        }

        var local_warnings: std.ArrayList(Warning) = .empty;
        var local_includes: std.ArrayList([]const u8) = .empty;
        var local_probes: std.ArrayList(IncludeProbe) = .empty;
        var local_settings = settings;
        local_settings.warnings = &local_warnings;
        local_settings.includes = &local_includes;
        local_settings.probes = &local_probes;
        const result = query_mod.query(
            self.gpa,
            arena,
            self.io,
            path,
            source,
            preprocessor_options,
            local_settings,
            kind,
        ) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => return err,
        };
        try copyWarnings(arena, settings, local_warnings.items);
        try copyLocalLists(arena, settings, local_includes.items, local_probes.items);

        var built = try buildEntry(
            self.gpa,
            self.io,
            fingerprint,
            path,
            kind,
            local_warnings.items,
            local_includes.items,
            local_probes.items,
            result,
        );
        defer if (built) |*entry| entry.deinit();
        if (built) |*entry| {
            if (self.disk) |*disk| disk.store(entry) catch {};
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.misses += 1;
        self.removeStaleLocked(path, kind, fingerprint);
        if (built) |*entry| {
            if (self.limits.max_entries > 0 and entry.bytes <= self.limits.max_bytes) {
                while (self.entries.items.len > 0 and
                    (self.entries.items.len >= self.limits.max_entries or
                        self.bytes + entry.bytes > self.limits.max_bytes))
                {
                    self.evictIndexLocked(0);
                }
                try self.entries.append(self.gpa, entry.*);
                self.bytes += entry.bytes;
                built = null;
            }
        }
        return result;
    }

    fn lookupLocked(
        self: *Cache,
        arena: std.mem.Allocator,
        path: []const u8,
        kind: Kind,
        fingerprint: [32]u8,
        preprocessor_options: Options,
        settings: Settings,
    ) !?QueryResult {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (entry.kind != kind or !std.mem.eql(u8, entry.path, path)) {
                index += 1;
                continue;
            }
            if (!std.mem.eql(u8, &entry.fingerprint, &fingerprint)) {
                self.invalidations += 1;
                self.removeIndexLocked(index);
                continue;
            }
            if (!try self.validateEntry(entry, preprocessor_options)) {
                if (self.disk) |*disk| disk.remove(entry.fingerprint);
                self.invalidations += 1;
                self.removeIndexLocked(index);
                continue;
            }
            if (settings.cancel) |cancel| try cancel.check();
            self.hits += 1;
            return try resultFromEntry(arena, settings, entry);
        }
        return null;
    }

    fn validateEntry(self: *Cache, entry: *const Entry, preprocessor_options: Options) !bool {
        for (entry.dependencies) |dependency| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                self.io,
                dependency.path,
                self.gpa,
                .limited(max_dependency_bytes),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            defer self.gpa.free(bytes);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            if (!std.mem.eql(u8, &digest, &dependency.digest)) return false;
        }
        if (entry.probes.len == 0) return true;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        for (entry.probes) |probe| {
            const resolved = try resolveProbe(arena, self.io, preprocessor_options, probe);
            if ((resolved != null) != probe.found) return false;
            if (resolved) |found| {
                if (probe.resolved_path == null or !std.mem.eql(u8, found, probe.resolved_path.?)) return false;
            } else if (probe.resolved_path != null) return false;
        }
        return true;
    }

    fn removeStaleLocked(self: *Cache, path: []const u8, kind: Kind, fingerprint: [32]u8) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (entry.kind != kind or !std.mem.eql(u8, entry.path, path) or
                std.mem.eql(u8, &entry.fingerprint, &fingerprint))
            {
                index += 1;
                continue;
            }
            self.invalidations += 1;
            self.removeIndexLocked(index);
        }
    }

    fn evictIndexLocked(self: *Cache, index: usize) void {
        self.evictions += 1;
        self.removeIndexLocked(index);
    }

    fn removeIndexLocked(self: *Cache, index: usize) void {
        var entry = self.entries.orderedRemove(index);
        self.bytes -= entry.bytes;
        entry.deinit();
    }
};

fn hashBytes(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    hasher.update(&length);
    hasher.update(bytes);
}

fn hashList(hasher: *std.crypto.hash.sha2.Sha256, list: []const []const u8) void {
    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, list.len, .little);
    hasher.update(&count);
    for (list) |item| hashBytes(hasher, item);
}

fn fingerprintOf(
    path: []const u8,
    source: []const u8,
    options: Options,
    settings: Settings,
    kind: Kind,
) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("crucible.query.cache.v1");
    hashBytes(&hasher, path);
    hashBytes(&hasher, source);
    hasher.update(&.{@backingInt(kind)});
    hashList(&hasher, options.quote_directories);
    hashList(&hasher, options.directories);
    hashList(&hasher, options.attributes);
    hashList(&hasher, options.builtins);
    hashBytes(&hasher, options.predefines);
    var number: [8]u8 = undefined;
    std.mem.writeInt(u64, &number, options.timestamp, .little);
    hasher.update(&number);
    hasher.update(&.{
        settings.optimization,
        @backingInt(settings.emit),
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
        @backingInt(settings.sse),
    });
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn buildEntry(
    gpa: std.mem.Allocator,
    io: std.Io,
    fingerprint: [32]u8,
    path: []const u8,
    kind: Kind,
    warnings: []const Warning,
    includes: []const []const u8,
    probes: []const IncludeProbe,
    result: QueryResult,
) !?Entry {
    var entry = try Entry.init(gpa, fingerprint, path, kind);
    errdefer entry.deinit();
    const arena = entry.allocator();
    switch (result) {
        .data => |bytes| entry.data = try arena.dupe(u8, bytes),
        .failed => |diagnostic| {
            entry.failed = true;
            entry.failed_line = diagnostic.line;
            entry.failed_path = try dupeText(arena, diagnostic.path);
            entry.failed_message = try dupeText(arena, diagnostic.message);
        },
    }
    if (warnings.len > 0) {
        const list = try arena.alloc(Warning, warnings.len);
        for (warnings, list) |warning, *slot| {
            slot.* = .{
                .path = try dupeText(arena, warning.path),
                .line = warning.line,
                .message = try dupeText(arena, warning.message),
            };
        }
        entry.warnings = list;
    }
    if (includes.len > 0) {
        const list = try arena.alloc([]const u8, includes.len);
        for (includes, list) |include, *slot| slot.* = try arena.dupe(u8, include);
        entry.includes = list;
    }
    if (probes.len > 0) {
        const list = try arena.alloc(IncludeProbe, probes.len);
        for (probes, list) |probe, *slot| {
            slot.* = .{
                .name = try arena.dupe(u8, probe.name),
                .angled = probe.angled,
                .next = probe.next,
                .found = probe.found,
                .from_path = try arena.dupe(u8, probe.from_path),
                .from_directory = probe.from_directory,
                .resolved_path = if (probe.resolved_path) |resolved| try arena.dupe(u8, resolved) else null,
            };
        }
        entry.probes = list;
    }
    if (includes.len > 0) {
        const dependencies = try arena.alloc(Dependency, includes.len);
        var count: usize = 0;
        for (includes) |include| {
            var duplicate = false;
            for (dependencies[0..count]) |known| {
                if (std.mem.eql(u8, known.path, include)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                io,
                include,
                gpa,
                .limited(max_dependency_bytes),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            defer gpa.free(bytes);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            dependencies[count] = .{
                .path = try arena.dupe(u8, include),
                .digest = digest,
            };
            count += 1;
        }
        if (count > 0) entry.dependencies = dependencies[0..count];
    }
    entry.bytes = entry.measure();
    return entry;
}

fn dupeText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return "";
    return arena.dupe(u8, text);
}

fn resultFromEntry(arena: std.mem.Allocator, settings: Settings, entry: *const Entry) !QueryResult {
    try copyWarnings(arena, settings, entry.warnings);
    try copyEntryLists(arena, settings, entry);
    return switch (entry.failed) {
        true => .{ .failed = Diagnostic{
            .path = if (entry.failed_path.len > 0) try arena.dupe(u8, entry.failed_path) else "",
            .line = entry.failed_line,
            .message = if (entry.failed_message.len > 0) try arena.dupe(u8, entry.failed_message) else "",
        } },
        false => .{ .data = try arena.dupe(u8, entry.data.?) },
    };
}

fn copyWarnings(arena: std.mem.Allocator, settings: Settings, warnings: []const Warning) !void {
    const output = settings.warnings orelse return;
    for (warnings) |warning| {
        try output.append(arena, .{
            .path = if (warning.path.len > 0) try arena.dupe(u8, warning.path) else "",
            .line = warning.line,
            .message = if (warning.message.len > 0) try arena.dupe(u8, warning.message) else "",
        });
    }
}

fn copyLocalLists(
    arena: std.mem.Allocator,
    settings: Settings,
    includes: []const []const u8,
    probes: []const IncludeProbe,
) !void {
    if (settings.includes) |output| {
        for (includes) |include| try output.append(arena, try arena.dupe(u8, include));
    }
    if (settings.probes) |output| {
        for (probes) |probe| {
            try output.append(arena, .{
                .name = try arena.dupe(u8, probe.name),
                .angled = probe.angled,
                .next = probe.next,
                .found = probe.found,
                .from_path = try arena.dupe(u8, probe.from_path),
                .from_directory = probe.from_directory,
                .resolved_path = if (probe.resolved_path) |resolved| try arena.dupe(u8, resolved) else null,
            });
        }
    }
}

fn copyEntryLists(arena: std.mem.Allocator, settings: Settings, entry: *const Entry) !void {
    if (settings.includes) |output| {
        for (entry.includes) |include| try output.append(arena, try arena.dupe(u8, include));
    }
    if (settings.probes) |output| {
        for (entry.probes) |probe| {
            try output.append(arena, .{
                .name = try arena.dupe(u8, probe.name),
                .angled = probe.angled,
                .next = probe.next,
                .found = probe.found,
                .from_path = try arena.dupe(u8, probe.from_path),
                .from_directory = probe.from_directory,
                .resolved_path = if (probe.resolved_path) |resolved| try arena.dupe(u8, resolved) else null,
            });
        }
    }
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn resolveProbe(
    arena: std.mem.Allocator,
    io: std.Io,
    options: Options,
    probe: IncludeProbe,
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
