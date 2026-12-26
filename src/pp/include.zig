const std = @import("std");
const Token = @import("token.zig").Token;
const File = @import("files.zig").File;
const expand = @import("expand.zig");
const capsule = @import("capsule.zig");
const preprocessor = @import("preprocessor.zig");

const Preprocessor = preprocessor.Preprocessor;
const Error = preprocessor.Error;

const max_file_bytes = 64 * 1024 * 1024;

const Header = struct {
    name: []const u8,
    angled: bool,
};

fn headerName(pp: *Preprocessor, tokens: []const Token, line: u32) Error!Header {
    if (tokens.len == 0) return pp.fail(line, "missing header name");
    const first = tokens[0];
    if (first.kind == .string) return .{ .name = first.text[1 .. first.text.len - 1], .angled = false };
    if (first.is(.less)) {
        // NOTE: a header name is not tokens, so its spelling is put back together.
        var name: std.ArrayList(u8) = .empty;
        for (tokens[1..]) |token| {
            if (token.is(.greater)) return .{ .name = name.items, .angled = true };
            if (name.items.len > 0 and token.flags.after_space) try name.append(pp.arena, ' ');
            try name.appendSlice(pp.arena, token.text);
        }
        return pp.fail(line, "unterminated header name");
    }
    const expanded = try expand.expandList(pp, tokens);
    if (expanded.len > 0 and (expanded[0].kind == .string or expanded[0].is(.less))) {
        return headerName(pp, expanded, line);
    }
    return pp.fail(line, "bad header name");
}

fn load(pp: *Preprocessor, path: []const u8, directory: ?usize) Error!?*File {
    if (pp.loaded.get(path)) |file| return file;
    const cached = pp.options.cache != null;
    const bytes = if (cached)
        std.Io.Dir.cwd().readFileAlloc(pp.io, path, pp.gpa, .limited(max_file_bytes)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        }
    else
        std.Io.Dir.cwd().readFileAlloc(pp.io, path, pp.arena, .limited(max_file_bytes)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
    defer if (cached) pp.gpa.free(bytes);
    const owned = try pp.arena.dupe(u8, path);
    const file = if (cached)
        try pp.addCachedFile(owned, bytes, directory)
    else
        try pp.addFile(owned, bytes, directory);
    try pp.loaded.put(pp.arena, owned, file);
    return file;
}

fn findFrom(pp: *Preprocessor, header: Header, next: bool, includer: *const File) Error!?*File {
    if (std.fs.path.isAbsolute(header.name)) return load(pp, header.name, null);

    var from: usize = 0;
    if (next) {
        if (includer.directory) |directory| from = directory + 1;
    } else if (!header.angled) {
        const folder = std.fs.path.dirname(includer.path) orelse ".";
        const path = try std.fs.path.join(pp.arena, &.{ folder, header.name });
        if (try load(pp, path, null)) |file| return file;
        for (pp.options.quote_directories) |quoted| {
            const candidate = try std.fs.path.join(pp.arena, &.{ quoted, header.name });
            if (try load(pp, candidate, null)) |file| return file;
        }
    }
    for (pp.options.directories[@min(from, pp.options.directories.len)..], from..) |directory, index| {
        const path = try std.fs.path.join(pp.arena, &.{ directory, header.name });
        if (try load(pp, path, index)) |file| return file;
    }
    return null;
}

pub fn resolveFrom(
    pp: *Preprocessor,
    from_path: []const u8,
    from_directory: ?usize,
    name: []const u8,
    angled: bool,
    next: bool,
) Error!?*File {
    var includer = File{
        .path = from_path,
        .tokens = &.{},
        .directory = from_directory,
    };
    return findFrom(pp, .{ .name = name, .angled = angled }, next, &includer);
}

pub fn exists(pp: *Preprocessor, operand: []const Token, line: u32, next: bool) Error!bool {
    const header = try headerName(pp, operand, line);
    const includer = pp.includes.items[pp.includes.items.len - 1].file;
    const found = try findFrom(pp, header, next, includer);
    try pp.observeInclude(
        header.name,
        header.angled,
        next,
        found != null,
        includer.path,
        includer.directory,
        found,
    );
    return found != null;
}

pub fn include(pp: *Preprocessor, tokens: []const Token, line: u32, next: bool) Error!void {
    const header = try headerName(pp, tokens, line);
    const includer = pp.includes.items[pp.includes.items.len - 1].file;
    const file = try findFrom(pp, header, next, includer);
    try pp.observeInclude(
        header.name,
        header.angled,
        next,
        file != null,
        includer.path,
        includer.directory,
        file,
    );
    const found = file orelse return pp.fail(line, "header not found");
    if (pp.trace != null) {
        if (found.once or !capsule.eligible(found.tokens)) pp.trace.?.valid = false;
        if (found.once) return;
        if (found.guard) |guard| {
            if (try pp.lookupMacro(guard) != null) return;
        }
        return pp.enterFile(found);
    }
    if (found.once) return;
    if (found.guard) |guard| {
        if (try pp.lookupMacro(guard) != null) return;
    }
    try pp.enterIncludedFile(found);
}

const spellings = blk: {
    @setEvalBranchQuota(1_000_000);
    var table: [256][]const u8 = undefined;
    for (&table, 0..) |*text, value| {
        text.* = std.fmt.comptimePrint("{d}", .{value});
    }
    break :blk table;
};

fn readResource(pp: *Preprocessor, path: []const u8) Error!?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(pp.io, path, pp.arena, .limited(max_file_bytes)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
    try pp.embedded.append(pp.arena, try pp.arena.dupe(u8, path));
    return bytes;
}

// NOTE: searched as a header of the same spelling would be.
fn findResource(pp: *Preprocessor, header: Header) Error!?[]const u8 {
    if (std.fs.path.isAbsolute(header.name)) return readResource(pp, header.name);
    if (!header.angled) {
        const includer = pp.includes.items[pp.includes.items.len - 1].file;
        const folder = std.fs.path.dirname(includer.path) orelse ".";
        if (try readResource(pp, try std.fs.path.join(pp.arena, &.{ folder, header.name }))) |found| return found;
        for (pp.options.quote_directories) |quoted| {
            if (try readResource(pp, try std.fs.path.join(pp.arena, &.{ quoted, header.name }))) |found| return found;
        }
    }
    for (pp.options.directories) |directory| {
        if (try readResource(pp, try std.fs.path.join(pp.arena, &.{ directory, header.name }))) |found| return found;
    }
    return null;
}

const Parameters = struct {
    limit: ?usize = null,
    prefix: []const Token = &.{},
    suffix: []const Token = &.{},
    if_empty: []const Token = &.{},
};

fn embedParameters(pp: *Preprocessor, tokens: []const Token, line: u32) Error!Parameters {
    var result = Parameters{};
    var at: usize = 0;
    while (at < tokens.len) {
        const name = std.mem.trim(u8, tokens[at].text, "_");
        if (at + 1 >= tokens.len or !tokens[at + 1].is(.l_paren)) return pp.fail(line, "bad #embed parameter");
        var depth: usize = 0;
        var end = at + 1;
        while (end < tokens.len) : (end += 1) {
            if (tokens[end].is(.l_paren)) depth += 1;
            if (!tokens[end].is(.r_paren)) continue;
            depth -= 1;
            if (depth == 0) break;
        }
        if (end == tokens.len) return pp.fail(line, "unterminated #embed parameter");

        const value = tokens[at + 2 .. end];
        if (std.mem.eql(u8, name, "limit")) {
            const expanded = try expand.expandList(pp, value);
            if (expanded.len != 1) return pp.fail(line, "bad #embed limit");
            result.limit = std.fmt.parseInt(usize, expanded[0].text, 0) catch return pp.fail(line, "bad #embed limit");
        } else if (std.mem.eql(u8, name, "prefix")) {
            result.prefix = value;
        } else if (std.mem.eql(u8, name, "suffix")) {
            result.suffix = value;
        } else if (std.mem.eql(u8, name, "if_empty")) {
            result.if_empty = value;
        } else return pp.fail(line, "unsupported #embed parameter");
        at = end + 1;
    }
    return result;
}

// NOTE: `#embed` stands for the bytes of a file, written as numbers between commas.
pub fn embed(pp: *Preprocessor, tokens: []const Token, line: u32) Error!void {
    if (tokens.len == 0) return pp.fail(line, "missing resource name");
    var name_end: usize = 1;
    if (tokens[0].is(.less)) {
        while (name_end < tokens.len and !tokens[name_end - 1].is(.greater)) : (name_end += 1) {}
    }
    const header = try headerName(pp, tokens[0..name_end], line);
    var bytes = try findResource(pp, header) orelse return pp.fail(line, "resource not found");
    const parameters = try embedParameters(pp, tokens[name_end..], line);
    if (parameters.limit) |limit| bytes = bytes[0..@min(limit, bytes.len)];

    var result: std.ArrayList(Token) = .empty;
    if (bytes.len == 0) {
        try result.appendSlice(pp.arena, parameters.if_empty);
    } else {
        try result.appendSlice(pp.arena, parameters.prefix);
        for (bytes, 0..) |byte, index| {
            var token = tokens[0];
            token.flags = .{ .after_space = true };
            if (index > 0) {
                token.kind = .punctuator;
                token.punctuator = .comma;
                token.text = ",";
                try result.append(pp.arena, token);
            }
            token.kind = .number;
            token.punctuator = .none;
            token.text = spellings[byte];
            try result.append(pp.arena, token);
        }
        try result.appendSlice(pp.arena, parameters.suffix);
    }
    try pp.contexts.append(pp.arena, .{ .tokens = result.items });
}
