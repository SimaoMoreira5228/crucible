const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

pub const schema_version = 2;
pub const max_headers = 4096;
pub const max_header_bytes = 16 * 1024 * 1024;
pub const max_total_header_bytes = 256 * 1024 * 1024;
pub const max_capsules = 4096;
pub const max_capsule_bytes = 8 * 1024 * 1024;
pub const max_total_capsule_bytes = 512 * 1024 * 1024;
pub const max_semantic_capsules = 4096;
pub const max_semantic_bytes = 8 * 1024 * 1024;
pub const max_total_semantic_bytes = 512 * 1024 * 1024;
pub const max_manifest_bytes = 16 * 1024 * 1024;

const ManifestHeader = struct {
    path: []const u8,
    size: u64,
    digest: [32]u8,
};

pub const CapsuleEntry = struct {
    name: []const u8,
    size: u64,
    digest: [32]u8,
};

pub const Loaded = struct {
    sysroot: []const u8,
    target: []const u8,
    predefine_digest: [32]u8,
    headers: usize,
    capsules: usize,
    semantic: usize,
    capsule_dir: []const u8,
    semantic_dir: []const u8,
    capsule_index: []const CapsuleEntry,
    semantic_index: []const CapsuleEntry,
};

pub const GenerateOptions = struct {
    sysroot: []const u8,
    target: []const u8,
    output: []const u8,
    predefines: []const u8 = "",
    verbose: bool = false,
};

pub fn hostTarget() []const u8 {
    return @tagName(builtin.cpu.arch);
}

pub fn profileDigest(predefines: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("crucible.sdk.profile.v1");
    hasher.update(predefines);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn generate(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    options: GenerateOptions,
) !bool {
    if (!std.mem.eql(u8, options.target, hostTarget())) {
        report("image target '{s}' does not match this compiler host '{s}'", .{
            options.target,
            hostTarget(),
        });
        return false;
    }
    const cwd = try std.process.currentPathAlloc(io, arena);
    const sysroot = try resolvePath(arena, cwd, options.sysroot);
    const output = try resolvePath(arena, cwd, options.output);
    if (exists(io, output)) {
        report("output {s} already exists", .{output});
        return false;
    }

    const parent = std.fs.path.dirname(output) orelse cwd;
    std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
        report("cannot create output directory {s}: {s}", .{ parent, @errorName(err) });
        return false;
    };
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    var staging_name: [48]u8 = undefined;
    const staging_base = std.fmt.bufPrint(&staging_name, ".sdk-image-{s}.tmp", .{nonce_hex}) catch unreachable;
    const staging = try std.fs.path.join(arena, &.{ parent, staging_base });
    std.Io.Dir.cwd().createDirPath(io, staging) catch |err| {
        report("cannot create staging directory: {s}", .{@errorName(err)});
        return false;
    };
    errdefer std.Io.Dir.cwd().deleteTree(io, staging) catch {};
    var keep_staging = false;
    defer if (!keep_staging) std.Io.Dir.cwd().deleteTree(io, staging) catch {};

    const capsule_dir = try std.fs.path.join(arena, &.{ staging, "capsules" });
    std.Io.Dir.cwd().createDirPath(io, capsule_dir) catch {
        report("cannot create capsule directory", .{});
        return false;
    };
    var capsules = try crucible.CapsuleCache.initPersistent(gpa, io, capsule_dir);
    defer capsules.deinit();
    const semantic_dir = try std.fs.path.join(arena, &.{ staging, "semantic" });
    std.Io.Dir.cwd().createDirPath(io, semantic_dir) catch {
        report("cannot create semantic capsule directory", .{});
        return false;
    };
    var semantic = try crucible.SemanticCache.initPersistent(gpa, io, semantic_dir);
    defer semantic.deinit();
    var lexical = crucible.LexicalCache.init(gpa, io);
    defer lexical.deinit();

    var headers: std.ArrayList([]const u8) = .empty;
    try collectHeaders(arena, io, sysroot, "", &headers, 0);
    std.mem.sort([]const u8, headers.items, {}, stringLessThan);
    if (headers.items.len == 0) {
        report("sysroot {s} contains no C headers", .{sysroot});
        return false;
    }
    if (headers.items.len > max_headers) {
        report("sysroot has too many headers: {d}", .{headers.items.len});
        return false;
    }

    var header_records: std.ArrayList(ManifestHeader) = .empty;
    var directories: std.ArrayList([]const u8) = .empty;
    try directories.append(arena, sysroot);
    var total_header_bytes: u64 = 0;
    for (headers.items) |relative| {
        const absolute = try std.fs.path.join(arena, &.{ sysroot, relative });
        const folder = std.fs.path.dirname(absolute) orelse sysroot;
        try appendUnique(arena, &directories, folder);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, absolute, arena, .limited(max_header_bytes)) catch |err| {
            report("cannot read header {s}: {s}", .{ absolute, @errorName(err) });
            return false;
        };
        total_header_bytes += bytes.len;
        if (total_header_bytes > max_total_header_bytes) {
            report("sysroot headers exceed image size limit", .{});
            return false;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try header_records.append(arena, .{ .path = relative, .size = bytes.len, .digest = digest });

        var header_arena: std.heap.ArenaAllocator = .init(gpa);
        defer header_arena.deinit();
        const include_source = try includeDirective(arena, absolute);
        var pp = try crucible.Preprocessor.init(gpa, header_arena.allocator(), io, .{
            .directories = directories.items,
            .quote_directories = directories.items,
            .predefines = options.predefines,
            .cache = &lexical,
            .preprocessor_cache = &capsules,
        });
        defer pp.deinit();
        var tokens: std.ArrayList(crucible.Token) = .empty;
        const processed = blk: {
            pp.start("sdk-image.c", include_source) catch break :blk false;
            while (true) {
                const token = pp.next() catch break :blk false;
                if (token.kind == .end) break :blk true;
                tokens.append(header_arena.allocator(), token) catch break :blk false;
            }
        };
        if (processed) {
            var parser = crucible.Parser.init(
                gpa,
                header_arena.allocator(),
                &pp.identifiers,
                tokens.items,
            ) catch return error.OutOfMemory;
            parser.capsule_cache = &semantic;
            _ = parser.parse() catch {};
        }
        if (options.verbose and !processed) {
            std.debug.print("crucible: sdk: skipped uncacheable header {s}\n", .{relative});
        }
    }

    var capsule_records: std.ArrayList(CapsuleEntry) = .empty;
    var total_capsule_bytes: u64 = 0;
    var capsule_iterator = try std.Io.Dir.cwd().openDir(io, capsule_dir, .{ .iterate = true });
    defer capsule_iterator.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var iterator = capsule_iterator.iterate();
    while (try iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".igpc")) continue;
        try files.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, files.items, {}, stringLessThan);
    if (files.items.len > max_capsules) {
        report("image has too many capsules", .{});
        return false;
    }
    for (files.items) |name| {
        const path = try std.fs.path.join(arena, &.{ capsule_dir, name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_capsule_bytes));
        total_capsule_bytes += bytes.len;
        if (total_capsule_bytes > max_total_capsule_bytes) {
            report("image capsules exceed size limit", .{});
            return false;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try capsule_records.append(arena, .{ .name = name, .size = bytes.len, .digest = digest });
    }

    var semantic_records: std.ArrayList(CapsuleEntry) = .empty;
    var total_semantic_bytes: u64 = 0;
    var semantic_directory = try std.Io.Dir.cwd().openDir(io, semantic_dir, .{ .iterate = true });
    defer semantic_directory.close(io);
    var semantic_files: std.ArrayList([]const u8) = .empty;
    var semantic_iterator = semantic_directory.iterate();
    while (try semantic_iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".igsem")) continue;
        try semantic_files.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, semantic_files.items, {}, stringLessThan);
    if (semantic_files.items.len > max_semantic_capsules) {
        report("image has too many semantic capsules", .{});
        return false;
    }
    for (semantic_files.items) |name| {
        const path = try std.fs.path.join(arena, &.{ semantic_dir, name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_semantic_bytes));
        total_semantic_bytes += bytes.len;
        if (total_semantic_bytes > max_total_semantic_bytes) {
            report("image semantic capsules exceed size limit", .{});
            return false;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try semantic_records.append(arena, .{ .name = name, .size = bytes.len, .digest = digest });
    }

    const manifest = try buildManifest(
        arena,
        options.target,
        sysroot,
        options.predefines,
        header_records.items,
        capsule_records.items,
        semantic_records.items,
    );
    const manifest_path = try std.fs.path.join(arena, &.{ staging, "index.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = manifest });
    var manifest_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(manifest, &manifest_digest, .{});
    const manifest_hex = std.fmt.bytesToHex(manifest_digest, .lower);
    const checksum_path = try std.fs.path.join(arena, &.{ staging, "index.sha256" });
    const checksum_line = try std.fmt.allocPrint(arena, "{s}\n", .{manifest_hex[0..]});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = checksum_path, .data = checksum_line });

    std.Io.Dir.cwd().rename(staging, std.Io.Dir.cwd(), output, io) catch |err| {
        report("cannot finish image {s}: {s}", .{ output, @errorName(err) });
        return false;
    };
    keep_staging = true;
    if (options.verbose) {
        std.debug.print(
            "crucible: sdk: wrote image {s} headers={d} capsules={d} semantic={d}\n",
            .{
                output,
                header_records.items.len,
                capsule_records.items.len,
                semantic_records.items.len,
            },
        );
    }
    return true;
}

pub fn load(
    arena: std.mem.Allocator,
    io: std.Io,
    image_path: []const u8,
    target: []const u8,
    predefines: []const u8,
) !?Loaded {
    const manifest_path = try std.fs.path.join(arena, &.{ image_path, "index.json" });
    const manifest = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(max_manifest_bytes)) catch return null;
    const checksum_path = try std.fs.path.join(arena, &.{ image_path, "index.sha256" });
    const checksum_bytes = std.Io.Dir.cwd().readFileAlloc(io, checksum_path, arena, .limited(128)) catch return null;
    const checksum = std.mem.trim(u8, checksum_bytes, " \t\r\n");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(manifest, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, checksum, &hex)) return null;

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{}) catch return null;
    if (root != .object) return null;
    const object = root.object;
    const schema = jsonInteger(object, "schema") orelse return null;
    if (schema != schema_version) return null;
    const image_target = jsonString(object, "target") orelse return null;
    if (!std.mem.eql(u8, image_target, hostTarget()) or !std.mem.eql(u8, image_target, target)) return null;
    const sysroot_text = jsonString(object, "sysroot") orelse return null;
    if (!std.fs.path.isAbsolute(sysroot_text)) return null;
    const expected_profile = profileDigest(predefines);
    const expected_hex = std.fmt.bytesToHex(expected_profile, .lower);
    const profile_text = jsonString(object, "predefine_digest") orelse return null;
    if (!std.mem.eql(u8, profile_text, &expected_hex)) return null;

    const headers_value = object.get("headers") orelse return null;
    if (headers_value != .array or headers_value.array.items.len > max_headers) return null;
    var total_header_bytes: u64 = 0;
    var previous_header: ?[]const u8 = null;
    for (headers_value.array.items) |item| {
        if (item != .object) return null;
        const path = jsonString(item.object, "path") orelse return null;
        if (!safeRelative(path)) return null;
        if (previous_header) |previous| {
            if (!std.mem.lessThan(u8, previous, path)) return null;
        }
        previous_header = path;
        const size = jsonInteger(item.object, "size") orelse return null;
        if (size < 0 or size > max_header_bytes) return null;
        const digest_text = jsonString(item.object, "digest") orelse return null;
        const expected = parseDigest(digest_text) orelse return null;
        const absolute = try std.fs.path.join(arena, &.{ sysroot_text, path });
        const expected_size: u64 = @intCast(size);
        if (!verifyFile(io, absolute, expected_size, expected, null, max_header_bytes)) return null;
        total_header_bytes += expected_size;
        if (total_header_bytes > max_total_header_bytes) return null;
    }

    const capsules_value = object.get("capsules") orelse return null;
    if (capsules_value != .array or capsules_value.array.items.len > max_capsules) return null;
    const capsule_dir = try std.fs.path.join(arena, &.{ image_path, "capsules" });
    const capsule_index = try arena.alloc(CapsuleEntry, capsules_value.array.items.len);
    var total_capsule_bytes: u64 = 0;
    var previous_capsule: ?[]const u8 = null;
    for (capsules_value.array.items, capsule_index) |item, *entry| {
        if (item != .object) return null;
        const name = jsonString(item.object, "name") orelse return null;
        if (!safeCapsuleName(name)) return null;
        if (previous_capsule) |previous| {
            if (!std.mem.lessThan(u8, previous, name)) return null;
        }
        previous_capsule = name;
        const size = jsonInteger(item.object, "size") orelse return null;
        if (size < 0 or size > max_capsule_bytes) return null;
        const digest_text = jsonString(item.object, "digest") orelse return null;
        const expected = parseDigest(digest_text) orelse return null;
        const absolute = try std.fs.path.join(arena, &.{ capsule_dir, name });
        const expected_size: u64 = @intCast(size);
        if (!verifyFile(io, absolute, expected_size, null, "IGCP", max_capsule_bytes)) return null;
        total_capsule_bytes += expected_size;
        if (total_capsule_bytes > max_total_capsule_bytes) return null;
        entry.* = .{ .name = name, .size = expected_size, .digest = expected };
    }

    const semantic_value = object.get("semantic") orelse return null;
    if (semantic_value != .array or semantic_value.array.items.len > max_semantic_capsules) return null;
    const semantic_dir = try std.fs.path.join(arena, &.{ image_path, "semantic" });
    const semantic_index = try arena.alloc(CapsuleEntry, semantic_value.array.items.len);
    var total_semantic_bytes: u64 = 0;
    var previous_semantic: ?[]const u8 = null;
    for (semantic_value.array.items, semantic_index) |item, *entry| {
        if (item != .object) return null;
        const name = jsonString(item.object, "name") orelse return null;
        if (!safeSemanticName(name)) return null;
        if (previous_semantic) |previous| {
            if (!std.mem.lessThan(u8, previous, name)) return null;
        }
        previous_semantic = name;
        const size = jsonInteger(item.object, "size") orelse return null;
        if (size < 0 or size > max_semantic_bytes) return null;
        const digest_text = jsonString(item.object, "digest") orelse return null;
        const expected = parseDigest(digest_text) orelse return null;
        const absolute = try std.fs.path.join(arena, &.{ semantic_dir, name });
        const expected_size: u64 = @intCast(size);
        if (!verifyFile(io, absolute, expected_size, null, "IGSM", max_semantic_bytes)) return null;
        total_semantic_bytes += expected_size;
        if (total_semantic_bytes > max_total_semantic_bytes) return null;
        entry.* = .{ .name = name, .size = expected_size, .digest = expected };
    }

    return .{
        .sysroot = sysroot_text,
        .target = image_target,
        .predefine_digest = expected_profile,
        .headers = headers_value.array.items.len,
        .capsules = capsule_index.len,
        .semantic = semantic_index.len,
        .capsule_dir = capsule_dir,
        .semantic_dir = semantic_dir,
        .capsule_index = capsule_index,
        .semantic_index = semantic_index,
    };
}

pub fn initCapsuleCache(gpa: std.mem.Allocator, io: std.Io, loaded: Loaded) !crucible.CapsuleCache {
    var cache = try crucible.CapsuleCache.initReadOnly(gpa, io, loaded.capsule_dir);
    errdefer cache.deinit();
    cache.requireExpected();
    for (loaded.capsule_index) |entry| try cache.addExpected(entry.name, entry.size, entry.digest);
    return cache;
}

pub fn initSemanticCache(gpa: std.mem.Allocator, io: std.Io, loaded: Loaded) !crucible.SemanticCache {
    var cache = try crucible.SemanticCache.initReadOnly(gpa, io, loaded.semantic_dir);
    errdefer cache.deinit();
    cache.requireExpected();
    for (loaded.semantic_index) |entry| try cache.addExpected(entry.name, entry.size, entry.digest);
    return cache;
}

fn verifyFile(
    io: std.Io,
    path: []const u8,
    expected_size: u64,
    expected_digest: ?[32]u8,
    expected_magic: ?[]const u8,
    max_bytes: usize,
) bool {
    if (expected_size > max_bytes) return false;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    if (stat.size != expected_size) return false;
    if (expected_magic) |magic| {
        var magic_buffer: [4]u8 = undefined;
        if (magic.len > magic_buffer.len or expected_size < magic.len) return false;
        const read = file.readPositionalAll(io, magic_buffer[0..magic.len], 0) catch return false;
        if (read != magic.len or !std.mem.eql(u8, magic_buffer[0..magic.len], magic)) return false;
    }
    if (expected_digest) |expected| {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var total: u64 = 0;
        while (true) {
            var buffers: [1][]u8 = .{buffer[0..]};
            const read = file.readStreaming(io, buffers[0..]) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return false,
            };
            if (read == 0) break;
            total += read;
            if (total > expected_size) return false;
            hasher.update(buffer[0..read]);
        }
        if (total != expected_size) return false;
        var actual: [32]u8 = undefined;
        hasher.final(&actual);
        if (!std.mem.eql(u8, &actual, &expected)) return false;
    }
    return true;
}

fn collectHeaders(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    relative: []const u8,
    output: *std.ArrayList([]const u8),
    depth: usize,
) !void {
    if (depth > 32) return;
    const directory_path = if (relative.len == 0) root else try std.fs.path.join(arena, &.{ root, relative });
    var dir = std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) {
            const next = if (relative.len == 0)
                try arena.dupe(u8, entry.name)
            else
                try std.fs.path.join(arena, &.{ relative, entry.name });
            try collectHeaders(arena, io, root, next, output, depth + 1);
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".h")) continue;
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const path = if (relative.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fs.path.join(arena, &.{ relative, entry.name });
        try output.append(arena, path);
    }
}

fn includeDirective(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "#include \"");
    for (path) |byte| {
        if (byte == '\\' or byte == '"') try text.append(arena, '\\');
        try text.append(arena, byte);
    }
    try text.appendSlice(arena, "\"\n");
    return text.items;
}

fn appendUnique(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(arena, value);
}

fn buildManifest(
    arena: std.mem.Allocator,
    target: []const u8,
    sysroot: []const u8,
    predefines: []const u8,
    headers: []const ManifestHeader,
    capsules: []const CapsuleEntry,
    semantic: []const CapsuleEntry,
) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"schema\":");
    try text.print(arena, "{d}", .{schema_version});
    try text.appendSlice(arena, ",\"target\":");
    try appendJsonString(arena, &text, target);
    try text.appendSlice(arena, ",\"sysroot\":");
    try appendJsonString(arena, &text, sysroot);
    try text.appendSlice(arena, ",\"predefine_digest\":");
    const profile = profileDigest(predefines);
    const profile_hex = std.fmt.bytesToHex(profile, .lower);
    try appendJsonString(arena, &text, &profile_hex);
    try text.appendSlice(arena, ",\"headers\":[");
    for (headers, 0..) |header, index| {
        if (index > 0) try text.append(arena, ',');
        try text.appendSlice(arena, "{\"path\":");
        try appendJsonString(arena, &text, header.path);
        try text.print(arena, ",\"size\":{d},\"digest\":\"", .{header.size});
        const hex = std.fmt.bytesToHex(header.digest, .lower);
        try text.appendSlice(arena, &hex);
        try text.appendSlice(arena, "\"}");
    }
    try text.appendSlice(arena, "],\"capsules\":[");
    for (capsules, 0..) |capsule, index| {
        if (index > 0) try text.append(arena, ',');
        try text.appendSlice(arena, "{\"name\":");
        try appendJsonString(arena, &text, capsule.name);
        try text.print(arena, ",\"size\":{d},\"digest\":\"", .{capsule.size});
        const hex = std.fmt.bytesToHex(capsule.digest, .lower);
        try text.appendSlice(arena, &hex);
        try text.appendSlice(arena, "\"}");
    }
    try text.appendSlice(arena, "],\"semantic\":[");
    for (semantic, 0..) |capsule, index| {
        if (index > 0) try text.append(arena, ',');
        try text.appendSlice(arena, "{\"name\":");
        try appendJsonString(arena, &text, capsule.name);
        try text.print(arena, ",\"size\":{d},\"digest\":\"", .{capsule.size});
        const hex = std.fmt.bytesToHex(capsule.digest, .lower);
        try text.appendSlice(arena, &hex);
        try text.appendSlice(arena, "\"}");
    }
    try text.appendSlice(arena, "]}\n");
    return text.items;
}

fn appendJsonString(arena: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) !void {
    try list.append(arena, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try list.appendSlice(arena, "\\\""),
            '\\' => try list.appendSlice(arena, "\\\\"),
            '\n' => try list.appendSlice(arena, "\\n"),
            '\r' => try list.appendSlice(arena, "\\r"),
            '\t' => try list.appendSlice(arena, "\\t"),
            else => {
                if (byte < 0x20) {
                    try list.print(arena, "\\u{x:0>4}", .{byte});
                } else {
                    try list.append(arena, byte);
                }
            },
        }
    }
    try list.append(arena, '"');
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

fn parseDigest(text: []const u8) ?[32]u8 {
    if (text.len != 64) return null;
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, text) catch return null;
    return digest;
}

fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn safeCapsuleName(name: []const u8) bool {
    if (name.len == 0 or !std.mem.endsWith(u8, name, ".igpc")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

fn safeSemanticName(name: []const u8) bool {
    if (name.len == 0 or !std.mem.endsWith(u8, name, ".igsem")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

fn resolvePath(arena: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(arena, &.{path});
    return std.fs.path.resolveAlloc(arena, &.{ base, path });
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn report(comptime format: []const u8, args: anytype) void {
    std.debug.print("crucible: sdk: " ++ format ++ "\n", args);
}
