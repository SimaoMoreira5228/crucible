const std = @import("std");

pub const Error = error{ InvalidArchive, UnsupportedArchive, OutOfMemory };

pub const Member = struct {
    name: []const u8,
    data: []const u8,
    offset: usize,
};

pub const Symbol = struct {
    name: []const u8,
    member: u32,
};

pub const Archive = struct {
    members: []const Member,
    symbols: []const Symbol,
    symbol_map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,

    pub fn membersForSymbol(self: *const Archive, name: []const u8) []const u32 {
        const list = self.symbol_map.get(name) orelse return &.{};
        return list.items;
    }
};

const RawMember = struct {
    name_field: []const u8,
    header_offset: usize,
    data: []const u8,
};

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!Archive {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "!<arch>\n")) return error.InvalidArchive;
    var raw: std.ArrayList(RawMember) = .empty;
    var position: usize = 8;
    while (position < bytes.len) {
        if (position + 60 > bytes.len) return error.InvalidArchive;
        const header = bytes[position..][0..60];
        if (!std.mem.eql(u8, header[58..60], "`\n")) return error.InvalidArchive;
        const size_text = std.mem.trim(u8, header[48..58], " ");
        if (size_text.len == 0) return error.InvalidArchive;
        const size = std.fmt.parseInt(usize, size_text, 10) catch return error.InvalidArchive;
        const data_start = std.math.add(usize, position, 60) catch return error.InvalidArchive;
        const data_end = std.math.add(usize, data_start, size) catch return error.InvalidArchive;
        if (data_end > bytes.len) return error.InvalidArchive;
        const raw_name = std.mem.trimEnd(u8, header[0..16], " ");
        if (raw_name.len == 0) return error.InvalidArchive;
        try raw.append(arena, .{
            .name_field = raw_name,
            .header_offset = position,
            .data = bytes[data_start..data_end],
        });
        const padded_end = std.math.add(usize, data_end, size & 1) catch return error.InvalidArchive;
        if (padded_end > bytes.len) return error.InvalidArchive;
        position = padded_end;
    }

    var long_names: ?[]const u8 = null;
    var symbol_table: ?[]const u8 = null;
    var members: std.ArrayList(Member) = .empty;
    var member_by_offset: std.AutoHashMapUnmanaged(usize, u32) = .empty;
    for (raw.items) |entry| {
        if (std.mem.eql(u8, entry.name_field, "//")) {
            if (long_names != null) return error.InvalidArchive;
            long_names = entry.data;
            continue;
        }
        if (std.mem.eql(u8, entry.name_field, "/")) {
            if (symbol_table != null) return error.InvalidArchive;
            symbol_table = entry.data;
            continue;
        }
        if (std.mem.eql(u8, entry.name_field, "/SYM64/") or
            std.mem.eql(u8, entry.name_field, "__.SYMDEF") or
            std.mem.eql(u8, entry.name_field, "__.SYMDEF SORTED") or
            std.mem.startsWith(u8, entry.name_field, "#1/"))
        {
            return error.UnsupportedArchive;
        }
        const name = try memberName(entry.name_field, long_names orelse &.{});
        const member_index: u32 = @intCast(members.items.len);
        try member_by_offset.put(arena, entry.header_offset, member_index);
        try members.append(arena, .{
            .name = name,
            .data = entry.data,
            .offset = entry.header_offset,
        });
    }

    const table = symbol_table orelse return error.InvalidArchive;
    if (table.len < 4) return error.InvalidArchive;
    const count = readBeU32(table, 0);
    const offsets_bytes = std.math.mul(usize, @as(usize, count), 4) catch return error.InvalidArchive;
    const names_start = std.math.add(usize, 4, offsets_bytes) catch return error.InvalidArchive;
    if (names_start > table.len) return error.InvalidArchive;
    var symbols: std.ArrayList(Symbol) = .empty;
    var names_position = names_start;
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const offset = readBeU32(table, 4 + index * 4);
        const names_end = std.mem.indexOfScalarPos(u8, table, names_position, 0) orelse return error.InvalidArchive;
        const name = table[names_position..names_end];
        names_position = names_end + 1;
        if (name.len == 0) return error.InvalidArchive;
        const member = member_by_offset.get(offset) orelse return error.InvalidArchive;
        try symbols.append(arena, .{ .name = name, .member = member });
    }

    var archive = Archive{
        .members = try members.toOwnedSlice(arena),
        .symbols = try symbols.toOwnedSlice(arena),
    };
    for (archive.symbols) |symbol| {
        const entry = try archive.symbol_map.getOrPut(arena, symbol.name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, symbol.member);
    }
    var lists = archive.symbol_map.valueIterator();
    while (lists.next()) |list| {
        std.mem.sort(u32, list.items, {}, lessThan);
    }
    return archive;
}

fn memberName(raw_name: []const u8, long_names: []const u8) Error![]const u8 {
    if (raw_name[0] == '/') {
        if (raw_name.len < 2) return error.InvalidArchive;
        const offset_text = raw_name[1..];
        for (offset_text) |character| {
            if (!std.ascii.isDigit(character)) return error.InvalidArchive;
        }
        const offset = std.fmt.parseInt(usize, offset_text, 10) catch return error.InvalidArchive;
        if (offset >= long_names.len) return error.InvalidArchive;
        const end = std.mem.indexOfAnyPos(u8, long_names, offset, "\n\x00") orelse long_names.len;
        var name = long_names[offset..end];
        if (name.len > 0 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
        if (name.len == 0) return error.InvalidArchive;
        return name;
    }
    var name = raw_name;
    if (name.len > 0 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
    if (name.len == 0) return error.InvalidArchive;
    return name;
}

fn readBeU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn lessThan(_: void, left: u32, right: u32) bool {
    return left < right;
}
