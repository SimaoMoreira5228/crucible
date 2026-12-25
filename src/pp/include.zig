const std = @import("std");
const Token = @import("token.zig").Token;
const File = @import("files.zig").File;
const expand = @import("expand.zig");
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
    const bytes = std.Io.Dir.cwd().readFileAlloc(pp.io, path, pp.arena, .limited(max_file_bytes)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
    const owned = try pp.arena.dupe(u8, path);
    const file = try pp.addFile(owned, bytes, directory);
    try pp.loaded.put(pp.arena, owned, file);
    return file;
}

fn find(pp: *Preprocessor, header: Header, next: bool) Error!?*File {
    if (std.fs.path.isAbsolute(header.name)) return load(pp, header.name, null);

    const includer = pp.includes.items[pp.includes.items.len - 1].file;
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

pub fn exists(pp: *Preprocessor, operand: []const Token, line: u32, next: bool) Error!bool {
    return try find(pp, try headerName(pp, operand, line), next) != null;
}

pub fn include(pp: *Preprocessor, tokens: []const Token, line: u32, next: bool) Error!void {
    const header = try headerName(pp, tokens, line);
    const file = try find(pp, header, next) orelse return pp.fail(line, "header not found");
    if (file.once) return;
    if (file.guard) |guard| {
        if (pp.macros.get(guard) != null) return;
    }
    try pp.enterFile(file);
}
