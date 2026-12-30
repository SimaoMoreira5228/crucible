const std = @import("std");
const cancel_mod = @import("cancel.zig");
const compile = @import("compile.zig");
const query_mod = @import("query.zig");
const pp = @import("pp/preprocessor.zig");

pub const Kind = query_mod.Kind;
pub const Options = pp.Options;
pub const Settings = compile.Settings;
pub const Diagnostic = compile.Diagnostic;
pub const Warning = compile.Warning;
pub const IncludeProbe = compile.IncludeProbe;
pub const Cancellation = cancel_mod.Cancellation;

const max_dependency_bytes = 64 * 1024 * 1024;

pub const Dependency = struct {
    path: []const u8,
    digest: [32]u8,
};

pub const QueryView = struct {
    kind: Kind,
    revision: u64,
    digest: [32]u8,
    data: []const u8 = &.{},
    diagnostic: ?Diagnostic = null,
    warnings: []const Warning = &.{},
    includes: []const []const u8 = &.{},
    probes: []const IncludeProbe = &.{},
    dependencies: []const Dependency = &.{},

    pub fn failed(self: *const QueryView) bool {
        return self.diagnostic != null;
    }
};

pub const Limits = struct {
    max_revisions: usize = 8,
    max_source_bytes: usize = 64 * 1024 * 1024,
};

pub const Edit = struct {
    start: usize,
    end: usize,
    replacement: []const u8 = "",
};

pub const Change = struct {
    // NOTE: borrowed until retained; store eviction releases only its own reference.
    snapshot: *const Snapshot,
    changed: bool,
};

fn dupeList(arena: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    if (items.len == 0) return &.{};
    const result = try arena.alloc([]const u8, items.len);
    for (items, result) |item, *slot| slot.* = try arena.dupe(u8, item);
    return result;
}

fn cloneOptions(arena: std.mem.Allocator, options: Options) !Options {
    return .{
        .quote_directories = try dupeList(arena, options.quote_directories),
        .directories = try dupeList(arena, options.directories),
        .attributes = try dupeList(arena, options.attributes),
        .builtins = try dupeList(arena, options.builtins),
        .predefines = try arena.dupe(u8, options.predefines),
        .timestamp = options.timestamp,
    };
}

fn scalarSettings(settings: Settings) Settings {
    return .{
        .optimization = settings.optimization,
        .emit = settings.emit,
        .pic = settings.pic,
        .keep_frame_pointer = settings.keep_frame_pointer,
        .stack_protector = settings.stack_protector,
        .cet = settings.cet,
        .debug = settings.debug,
        .check_overflow = settings.check_overflow,
        .check_bounds = settings.check_bounds,
        .check_null = settings.check_null,
        .c89 = settings.c89,
        .wrap_signed = settings.wrap_signed,
        .sse = settings.sse,
    };
}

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

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn snapshotDigest(
    path: []const u8,
    source: []const u8,
    options: Options,
    settings: Settings,
) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("crucible.tooling.snapshot.v1");
    hashBytes(&hasher, path);
    hashBytes(&hasher, source);
    hashList(&hasher, options.quote_directories);
    hashList(&hasher, options.directories);
    hashList(&hasher, options.attributes);
    hashList(&hasher, options.builtins);
    hashBytes(&hasher, options.predefines);
    var timestamp: [8]u8 = undefined;
    std.mem.writeInt(u64, &timestamp, options.timestamp, .little);
    hasher.update(&timestamp);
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

pub const Snapshot = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    refs: std.atomic.Value(usize),
    revision_number: u64,
    content_digest: [32]u8,
    path_bytes: []const u8,
    source_bytes: []const u8,
    options: Options,
    query_settings: Settings,
    views: [2]?*const QueryView = .{ null, null },
    mutex: std.Io.Mutex = .init,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        revision_id: u64,
        from_path: []const u8,
        bytes: []const u8,
        preprocessor_options: Options,
        query_settings: Settings,
    ) !*Snapshot {
        const self = try gpa.create(Snapshot);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .refs = .init(1),
            .revision_number = revision_id,
            .content_digest = snapshotDigest(from_path, bytes, preprocessor_options, query_settings),
            .path_bytes = &.{},
            .source_bytes = &.{},
            .options = .{},
            .query_settings = scalarSettings(query_settings),
        };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.path_bytes = try arena.dupe(u8, from_path);
        self.source_bytes = try arena.dupe(u8, bytes);
        self.options = try cloneOptions(arena, preprocessor_options);
        return self;
    }

    pub fn retain(self: *const Snapshot) *Snapshot {
        const mutable = @constCast(self);
        _ = mutable.refs.fetchAdd(1, .monotonic);
        return mutable;
    }

    pub fn release(self: *const Snapshot) void {
        const mutable = @constCast(self);
        if (mutable.refs.fetchSub(1, .acq_rel) == 1) mutable.deinit();
    }

    fn deinit(self: *Snapshot) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn revision(self: *const Snapshot) u64 {
        return self.revision_number;
    }

    pub fn digest(self: *const Snapshot) [32]u8 {
        return self.content_digest;
    }

    pub fn path(self: *const Snapshot) []const u8 {
        return self.path_bytes;
    }

    pub fn source(self: *const Snapshot) []const u8 {
        return self.source_bytes;
    }

    pub fn view(self: *const Snapshot, kind: Kind, cancel: ?Cancellation) !*const QueryView {
        const mutable = @constCast(self);
        const io = mutable.io;
        if (cancel) |token| try token.check();
        mutable.mutex.lockUncancelable(io);
        defer mutable.mutex.unlock(io);
        if (cancel) |token| try token.check();
        const index: usize = @backingInt(kind);
        if (mutable.views[index]) |found| {
            if (try mutable.validateView(found, cancel)) {
                if (cancel) |token| try token.check();
                return found;
            }
            mutable.views[index] = null;
        }

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        var warnings: std.ArrayList(Warning) = .empty;
        var includes: std.ArrayList([]const u8) = .empty;
        var probes: std.ArrayList(IncludeProbe) = .empty;
        var settings = self.query_settings;
        settings.warnings = &warnings;
        settings.includes = &includes;
        settings.probes = &probes;
        settings.cancel = cancel;
        const result = query_mod.query(
            self.gpa,
            temporary,
            io,
            self.path_bytes,
            self.source_bytes,
            self.options,
            settings,
            kind,
        ) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => return err,
        };
        if (cancel) |token| try token.check();

        const arena = mutable.arena.allocator();
        const created = try arena.create(QueryView);
        created.* = .{
            .kind = kind,
            .revision = self.revision_number,
            .digest = self.content_digest,
        };
        switch (result) {
            .data => |bytes| created.data = try arena.dupe(u8, bytes),
            .failed => |diagnostic| {
                created.diagnostic = .{
                    .path = if (diagnostic.path.len > 0) try arena.dupe(u8, diagnostic.path) else "",
                    .line = diagnostic.line,
                    .message = if (diagnostic.message.len > 0) try arena.dupe(u8, diagnostic.message) else "",
                };
            },
        }
        if (warnings.items.len > 0) {
            const list = try arena.alloc(Warning, warnings.items.len);
            for (warnings.items, list) |warning, *slot| {
                slot.* = .{
                    .path = if (warning.path.len > 0) try arena.dupe(u8, warning.path) else "",
                    .line = warning.line,
                    .message = if (warning.message.len > 0) try arena.dupe(u8, warning.message) else "",
                };
            }
            created.warnings = list;
        }
        if (includes.items.len > 0) {
            std.mem.sort([]const u8, includes.items, {}, stringLessThan);
            const list = try arena.alloc([]const u8, includes.items.len);
            var unique: usize = 0;
            for (includes.items) |include| {
                if (unique > 0 and std.mem.eql(u8, list[unique - 1], include)) continue;
                list[unique] = try arena.dupe(u8, include);
                unique += 1;
            }
            created.includes = list[0..unique];
        }
        if (probes.items.len > 0) {
            const list = try arena.alloc(IncludeProbe, probes.items.len);
            for (probes.items, list) |probe, *slot| {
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
            created.probes = list;
        }
        if (try mutable.buildDependencies(arena, created.includes)) |dependencies| {
            created.dependencies = dependencies;
            mutable.views[index] = created;
        }
        return created;
    }

    fn buildDependencies(
        self: *const Snapshot,
        arena: std.mem.Allocator,
        includes: []const []const u8,
    ) !?[]const Dependency {
        if (includes.len == 0) return &.{};
        var list: std.ArrayList(Dependency) = .empty;
        defer list.deinit(self.gpa);
        for (includes) |include| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                self.io,
                include,
                self.gpa,
                .limited(max_dependency_bytes),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            defer self.gpa.free(bytes);
            var hashed: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hashed, .{});
            const stored = try arena.dupe(u8, include);
            try list.append(self.gpa, .{ .path = stored, .digest = hashed });
        }
        const result = try arena.alloc(Dependency, list.items.len);
        @memcpy(result, list.items);
        return result;
    }

    fn validateView(
        self: *const Snapshot,
        cached: *const QueryView,
        cancel: ?Cancellation,
    ) !bool {
        for (cached.dependencies) |dependency| {
            if (cancel) |token| try token.check();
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
            var hashed: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hashed, .{});
            if (!std.mem.eql(u8, &hashed, &dependency.digest)) return false;
        }
        if (cached.probes.len == 0) return true;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        for (cached.probes) |probe| {
            if (cancel) |token| try token.check();
            const resolved = try resolveProbe(arena, self.io, self.options, probe);
            if ((resolved != null) != probe.found) return false;
            if (resolved) |found| {
                if (probe.resolved_path == null or !std.mem.eql(u8, found, probe.resolved_path.?)) return false;
            } else if (probe.resolved_path != null) return false;
        }
        return true;
    }

    pub fn tokens(self: *const Snapshot, cancel: ?Cancellation) !*const QueryView {
        return self.view(.tokens, cancel);
    }

    pub fn ast(self: *const Snapshot, cancel: ?Cancellation) !*const QueryView {
        return self.view(.ast, cancel);
    }
};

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

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    limits: Limits,
    mutex: std.Io.Mutex = .init,
    revisions: std.ArrayList(*Snapshot) = .empty,
    current: ?*Snapshot = null,
    next_revision: u64 = 1,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Store {
        return .{ .gpa = gpa, .io = io, .limits = .{} };
    }

    pub fn initWithLimits(gpa: std.mem.Allocator, io: std.Io, limits: Limits) Store {
        return .{ .gpa = gpa, .io = io, .limits = limits };
    }

    pub fn deinit(self: *Store) void {
        for (self.revisions.items) |snapshot| snapshot.release();
        self.revisions.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn currentSnapshot(self: *Store) ?*const Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.current) |snapshot| return snapshot;
        return null;
    }

    pub fn snapshotAt(self: *Store, revision_id: u64) ?*const Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.revisions.items) |snapshot| {
            if (snapshot.revision_number == revision_id) return snapshot;
        }
        return null;
    }

    pub fn revisionCount(self: *Store) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.revisions.items.len;
    }

    pub fn update(
        self: *Store,
        path: []const u8,
        source: []const u8,
        options: Options,
        settings: Settings,
    ) !Change {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.installLocked(path, source, options, scalarSettings(settings));
    }

    pub fn apply(self: *Store, edits: []const Edit) !Change {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const previous = self.current orelse return error.NoRevision;
        return self.applyFromLocked(previous, edits);
    }

    pub fn applyFrom(self: *Store, base: *const Snapshot, edits: []const Edit) !Change {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.applyFromLocked(base, edits);
    }

    fn applyFromLocked(self: *Store, base: *const Snapshot, edits: []const Edit) !Change {
        if (edits.len == 0) return .{ .snapshot = base, .changed = false };
        var changed_source: std.ArrayList(u8) = .empty;
        defer changed_source.deinit(self.gpa);
        var cursor: usize = 0;
        for (edits) |edit| {
            if (edit.start < cursor or edit.end < edit.start or edit.end > base.source_bytes.len) {
                return error.InvalidEdit;
            }
            try changed_source.appendSlice(self.gpa, base.source_bytes[cursor..edit.start]);
            try changed_source.appendSlice(self.gpa, edit.replacement);
            cursor = edit.end;
        }
        try changed_source.appendSlice(self.gpa, base.source_bytes[cursor..]);
        return self.installLocked(
            base.path_bytes,
            changed_source.items,
            base.options,
            base.query_settings,
        );
    }

    fn installLocked(
        self: *Store,
        path: []const u8,
        source: []const u8,
        options: Options,
        settings: Settings,
    ) !Change {
        if (source.len > self.limits.max_source_bytes) return error.SourceTooLarge;
        const digest = snapshotDigest(path, source, options, settings);
        if (self.current) |existing| {
            if (std.mem.eql(u8, &existing.content_digest, &digest)) {
                return .{ .snapshot = existing, .changed = false };
            }
        }
        const snapshot = try Snapshot.init(self.gpa, self.io, self.next_revision, path, source, options, settings);
        errdefer snapshot.release();
        try self.revisions.append(self.gpa, snapshot);
        self.current = snapshot;
        self.next_revision += 1;
        const max_revisions = @max(self.limits.max_revisions, 1);
        while (self.revisions.items.len > max_revisions) {
            const oldest = self.revisions.orderedRemove(0);
            oldest.release();
        }
        return .{ .snapshot = snapshot, .changed = true };
    }
};
