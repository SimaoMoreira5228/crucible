const std = @import("std");
const compile = @import("compile.zig");
const query_mod = @import("query.zig");

const Kind = query_mod.Kind;
const Options = @import("pp/preprocessor.zig").Options;
const Settings = compile.Settings;
const QueryResult = query_mod.QueryResult;
const Diagnostic = compile.Diagnostic;
const Warning = compile.Warning;
const IncludeProbe = compile.IncludeProbe;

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

const Dependency = struct {
    path: []u8,
    digest: [32]u8,
};

const StoredProbe = struct {
    name: []u8,
    angled: bool,
    next: bool,
    found: bool,
    from_path: []u8,
    from_directory: ?usize,
    resolved_path: ?[]u8,
};

const Entry = struct {
    fingerprint: [32]u8,
    path: []u8,
    kind: Kind,
    data: ?[]u8 = null,
    failed: bool = false,
    failed_path: []u8 = &.{},
    failed_line: u32 = 0,
    failed_message: []u8 = &.{},
    warnings: []Warning = &.{},
    includes: [][]u8 = &.{},
    probes: []StoredProbe = &.{},
    dependencies: []Dependency = &.{},
    bytes: usize = 0,

    fn deinit(self: *Entry, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        if (self.data) |data| gpa.free(data);
        if (self.failed_path.len > 0) gpa.free(self.failed_path);
        if (self.failed_message.len > 0) gpa.free(self.failed_message);
        for (self.warnings) |warning| {
            if (warning.path.len > 0) gpa.free(warning.path);
            if (warning.message.len > 0) gpa.free(warning.message);
        }
        if (self.warnings.len > 0) gpa.free(self.warnings);
        for (self.includes) |include| gpa.free(include);
        if (self.includes.len > 0) gpa.free(self.includes);
        for (self.probes) |probe| {
            gpa.free(probe.name);
            gpa.free(probe.from_path);
            if (probe.resolved_path) |resolved| gpa.free(resolved);
        }
        if (self.probes.len > 0) gpa.free(self.probes);
        for (self.dependencies) |dependency| gpa.free(dependency.path);
        if (self.dependencies.len > 0) gpa.free(self.dependencies);
    }
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    limits: Limits,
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

    pub fn deinit(self: *Cache) void {
        for (self.entries.items) |*entry| entry.deinit(self.gpa);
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
            const outcome = try self.lookupLocked(arena, path, kind, fingerprint, preprocessor_options, settings);
            if (outcome) |result| return result;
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

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.misses += 1;
        self.removeStaleLocked(path, kind, fingerprint);
        var entry = try buildEntry(
            self.gpa,
            self.io,
            fingerprint,
            path,
            kind,
            preprocessor_options,
            local_warnings.items,
            local_includes.items,
            local_probes.items,
            result,
        );
        if (entry.bytes <= self.limits.max_bytes) {
            while (self.entries.items.len > 0 and
                (self.entries.items.len >= self.limits.max_entries or
                    self.bytes + entry.bytes > self.limits.max_bytes))
            {
                self.evictIndexLocked(0);
            }
            try self.entries.append(self.gpa, entry);
            self.bytes += entry.bytes;
        } else {
            entry.deinit(self.gpa);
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
            if (!self.validateLocked(entry, preprocessor_options)) {
                self.invalidations += 1;
                self.removeIndexLocked(index);
                continue;
            }
            if (settings.cancel) |cancel| try cancel.check();
            self.hits += 1;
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
        return null;
    }

    fn validateLocked(self: *Cache, entry: *const Entry, preprocessor_options: Options) bool {
        for (entry.dependencies) |dependency| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                self.io,
                dependency.path,
                self.gpa,
                .limited(max_dependency_bytes),
            ) catch return false;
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
            const resolved = resolveProbe(arena, self.io, preprocessor_options, probe) catch return false;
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
        entry.deinit(self.gpa);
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
        @intFromBool(settings.debug),
        @intFromBool(settings.check_overflow),
        @intFromBool(settings.check_bounds),
        @intFromBool(settings.check_null),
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
    options: Options,
    warnings: []const Warning,
    includes: []const []const u8,
    probes: []const IncludeProbe,
    result: QueryResult,
) !Entry {
    _ = options;
    var entry = Entry{
        .fingerprint = fingerprint,
        .path = try gpa.dupe(u8, path),
        .kind = kind,
    };
    errdefer entry.deinit(gpa);
    var used: usize = entry.path.len + @sizeOf(Entry);
    switch (result) {
        .data => |bytes| {
            entry.data = try gpa.dupe(u8, bytes);
            used += bytes.len;
        },
        .failed => |diagnostic| {
            entry.failed = true;
            entry.failed_line = diagnostic.line;
            if (diagnostic.path.len > 0) {
                entry.failed_path = try gpa.dupe(u8, diagnostic.path);
                used += diagnostic.path.len;
            }
            if (diagnostic.message.len > 0) {
                entry.failed_message = try gpa.dupe(u8, diagnostic.message);
                used += diagnostic.message.len;
            }
        },
    }
    var warnings_list: std.ArrayList(Warning) = .empty;
    defer warnings_list.deinit(gpa);
    for (warnings) |warning| {
        const copy = Warning{
            .path = if (warning.path.len > 0) try gpa.dupe(u8, warning.path) else "",
            .line = warning.line,
            .message = if (warning.message.len > 0) try gpa.dupe(u8, warning.message) else "",
        };
        warnings_list.append(gpa, copy) catch |err| {
            if (copy.path.len > 0) gpa.free(copy.path);
            if (copy.message.len > 0) gpa.free(copy.message);
            return err;
        };
        used += copy.path.len + copy.message.len + @sizeOf(Warning);
    }
    entry.warnings = try warnings_list.toOwnedSlice(gpa);

    var includes_list: std.ArrayList([]u8) = .empty;
    defer includes_list.deinit(gpa);
    for (includes) |include| {
        const copy = try gpa.dupe(u8, include);
        includes_list.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
        used += include.len;
    }
    entry.includes = try includes_list.toOwnedSlice(gpa);

    var probes_list: std.ArrayList(StoredProbe) = .empty;
    defer probes_list.deinit(gpa);
    for (probes) |probe| {
        const copy = StoredProbe{
            .name = try gpa.dupe(u8, probe.name),
            .angled = probe.angled,
            .next = probe.next,
            .found = probe.found,
            .from_path = try gpa.dupe(u8, probe.from_path),
            .from_directory = probe.from_directory,
            .resolved_path = if (probe.resolved_path) |resolved| try gpa.dupe(u8, resolved) else null,
        };
        probes_list.append(gpa, copy) catch |err| {
            gpa.free(copy.name);
            gpa.free(copy.from_path);
            if (copy.resolved_path) |resolved| gpa.free(resolved);
            return err;
        };
        used += copy.name.len + copy.from_path.len + @sizeOf(StoredProbe);
        if (copy.resolved_path) |resolved| used += resolved.len;
    }
    entry.probes = try probes_list.toOwnedSlice(gpa);

    var dependencies: std.ArrayList(Dependency) = .empty;
    defer dependencies.deinit(gpa);
    for (includes) |include| {
        if (std.mem.eql(u8, include, path)) continue;
        var duplicate = false;
        for (dependencies.items) |known| {
            if (std.mem.eql(u8, known.path, include)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, include, gpa, .limited(max_dependency_bytes)) catch continue;
        defer gpa.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const owned = try gpa.dupe(u8, include);
        dependencies.append(gpa, .{ .path = owned, .digest = digest }) catch |err| {
            gpa.free(owned);
            return err;
        };
        used += include.len + @sizeOf(Dependency);
    }
    entry.dependencies = try dependencies.toOwnedSlice(gpa);
    entry.bytes = used;
    return entry;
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
    probe: StoredProbe,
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
