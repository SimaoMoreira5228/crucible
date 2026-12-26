const std = @import("std");

pub const Bind = enum {
    local,
    global,
    weak,
};

pub const SymbolLocation = union(enum) {
    undefined,
    absolute: u64,
    section: struct {
        index: usize,
        offset: u64,
    },
    dropped,
};

pub const Symbol = struct {
    name: []const u8,
    bind: Bind,
    tls: bool = false,
    location: SymbolLocation,
};

pub const SectionKind = enum {
    text,
    rodata,
    data,
    bss,
    tdata,
    tbss,
    init_array,
    fini_array,
    eh_frame,
    debug,
};

pub const Section = struct {
    name: []const u8,
    kind: SectionKind,
    data: []const u8,
    size: u64,
    copy_size: u64,
    alignment: u64,
    out_addr: u64 = 0,
    out_offset: u64 = 0,
    debug_base: u64 = 0,
    tls_offset: u64 = 0,
    has_group: bool = false,
    in_group: bool = false,
    discarded: bool = false,
};

pub const Relocation = struct {
    section_index: usize,
    offset: u64,
    symbol_index: u32,
    kind: u32,
    addend: i64,
};

pub const Group = struct {
    signature: []const u8,
    members: []const usize,
};

pub const Object = struct {
    sections: []Section,
    symbols: []Symbol,
    relocations: []Relocation,
    groups: []const Group,
};

pub const ParseError = error{
    InvalidObject,
    UnsupportedObject,
    UnsupportedSection,
    UnsupportedSymbol,
    OutOfMemory,
};

pub const r_x86_64_none: u32 = 0;
pub const r_x86_64_64: u32 = 1;
pub const r_x86_64_pc32: u32 = 2;
pub const r_x86_64_plt32: u32 = 4;
pub const r_x86_64_gotpcrel: u32 = 9;
pub const r_x86_64_32: u32 = 10;
pub const r_x86_64_32s: u32 = 11;
pub const r_x86_64_dtpoff64: u32 = 17;
pub const r_x86_64_tpoff64: u32 = 18;
pub const r_x86_64_tlsgd: u32 = 19;
pub const r_x86_64_tlsld: u32 = 20;
pub const r_x86_64_dtpoff32: u32 = 21;
pub const r_x86_64_gottpoff: u32 = 22;
pub const r_x86_64_gotpc32_tlsdesc: u32 = 34;
pub const r_x86_64_tlsdesc_call: u32 = 35;
pub const r_x86_64_tpoff32: u32 = 23;
pub const r_x86_64_gotpcrelx: u32 = 41;
pub const r_x86_64_rex_gotpcrelx: u32 = 42;

const elfclass64: u8 = 2;
const elfdata2lsb: u8 = 1;
const et_rel: u16 = 1;
const em_x86_64: u16 = 62;
const sht_progbits: u32 = 1;
const sht_symtab: u32 = 2;
const sht_strtab: u32 = 3;
const sht_rela: u32 = 4;
const sht_note: u32 = 7;
const sht_x86_64_unwind: u32 = 0x70000001;
const sht_nobits: u32 = 8;
const sht_init_array: u32 = 14;
const sht_fini_array: u32 = 15;
const sht_group: u32 = 17;
const grp_comdat: u32 = 1;
const shf_write: u64 = 0x1;
const shf_alloc: u64 = 0x2;
const shf_execinstr: u64 = 0x4;
const shf_group: u64 = 0x200;
const shf_tls: u64 = 0x400;
const shf_compressed: u64 = 0x800;
const shn_undef: u16 = 0;
const shn_abs: u16 = 0xfff1;
const shn_common: u16 = 0xfff2;

const RawSection = struct {
    name_offset: u32,
    section_type: u32,
    flags: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    alignment: u64,
    entsize: u64,
};

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ParseError!Object {
    if (bytes.len < 64) return error.InvalidObject;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.InvalidObject;
    if (bytes[4] != elfclass64 or bytes[5] != elfdata2lsb) return error.UnsupportedObject;
    if (bytes[6] != 1 or readU32(bytes, 20) != 1) return error.UnsupportedObject;
    if (readU16(bytes, 16) != et_rel or readU16(bytes, 18) != em_x86_64) return error.UnsupportedObject;
    const section_offset = readU64(bytes, 40);
    const section_entry_size = readU16(bytes, 58);
    const section_count = readU16(bytes, 60);
    const section_names_index = readU16(bytes, 62);
    if (section_offset == 0 or section_count == 0 or section_entry_size < 64) return error.InvalidObject;
    if (section_names_index == 0 or section_names_index >= section_count) return error.InvalidObject;
    const shstr = try rawSection(bytes, section_offset, section_entry_size, section_names_index);
    if (shstr.section_type != sht_strtab) return error.InvalidObject;
    const section_names = try checkedSlice(bytes, shstr.offset, shstr.size);

    const section_map = try arena.alloc(?usize, section_count);
    @memset(section_map, null);
    var sections: std.ArrayList(Section) = .empty;
    var rela_sections: std.ArrayList(RawSection) = .empty;
    var group_sections: std.ArrayList(RawSection) = .empty;
    var symtab: ?RawSection = null;
    var symtab_index: ?usize = null;

    var index: usize = 1;
    while (index < section_count) : (index += 1) {
        const raw = try rawSection(bytes, section_offset, section_entry_size, index);
        const name = try stringAt(section_names, raw.name_offset);
        if (std.mem.startsWith(u8, name, ".zdebug")) return error.UnsupportedSection;
        if (raw.section_type == sht_symtab) {
            if (symtab != null) return error.InvalidObject;
            symtab = raw;
            symtab_index = index;
            continue;
        }
        if (raw.section_type == sht_rela) {
            try rela_sections.append(arena, raw);
            continue;
        }
        if (raw.section_type == sht_group) {
            try group_sections.append(arena, raw);
            continue;
        }
        if (std.mem.startsWith(u8, name, ".debug")) {
            if (raw.section_type != sht_progbits) return error.UnsupportedSection;
            if (raw.flags & shf_alloc != 0) return error.UnsupportedSection;
            const data = try checkedSlice(bytes, raw.offset, raw.size);
            const alignment = try sectionAlignment(raw);
            section_map[index] = sections.items.len;
            try sections.append(arena, .{
                .name = name,
                .kind = .debug,
                .data = data,
                .size = raw.size,
                .copy_size = raw.size,
                .alignment = alignment,
                .has_group = raw.flags & shf_group != 0,
            });
            continue;
        }
        if (raw.flags & shf_alloc == 0) {
            if (raw.flags & shf_group != 0) return error.InvalidObject;
            continue;
        }
        if (raw.flags & shf_compressed != 0) return error.UnsupportedSection;
        if (std.mem.eql(u8, name, ".eh_frame_hdr") or
            std.mem.eql(u8, name, ".ctors") or
            std.mem.eql(u8, name, ".dtors") or
            std.mem.eql(u8, name, ".init") or
            std.mem.eql(u8, name, ".fini") or
            std.mem.eql(u8, name, ".preinit_array") or
            std.mem.eql(u8, name, ".jcr"))
        {
            return error.UnsupportedSection;
        }
        if (raw.section_type != sht_progbits and raw.section_type != sht_note and
            raw.section_type != sht_nobits and raw.section_type != sht_init_array and
            raw.section_type != sht_fini_array and raw.section_type != sht_x86_64_unwind)
        {
            return error.UnsupportedSection;
        }
        const alignment = try sectionAlignment(raw);
        const data = if (raw.section_type == sht_nobits)
            ""
        else
            try checkedSlice(bytes, raw.offset, raw.size);
        const kind: SectionKind = if (raw.flags & shf_tls != 0)
            if (raw.section_type == sht_nobits) .tbss else .tdata
        else if (std.mem.startsWith(u8, name, ".init_array"))
            .init_array
        else if (std.mem.startsWith(u8, name, ".fini_array"))
            .fini_array
        else if (std.mem.eql(u8, name, ".eh_frame"))
            .eh_frame
        else if (raw.section_type == sht_nobits)
            .bss
        else if (raw.flags & shf_execinstr != 0)
            .text
        else if (raw.flags & shf_write != 0)
            .data
        else
            .rodata;
        section_map[index] = sections.items.len;
        try sections.append(arena, .{
            .name = name,
            .kind = kind,
            .data = data,
            .size = raw.size,
            .copy_size = raw.size,
            .alignment = alignment,
            .has_group = raw.flags & shf_group != 0,
        });
    }

    const symtab_raw = symtab orelse return error.InvalidObject;
    const actual_symtab_index = symtab_index orelse return error.InvalidObject;
    const string_table = try rawSection(bytes, section_offset, section_entry_size, symtab_raw.link);
    if (string_table.section_type != sht_strtab) return error.InvalidObject;
    const symbol_names = try checkedSlice(bytes, string_table.offset, string_table.size);
    const symbol_entry_size: usize = @intCast(if (symtab_raw.entsize == 0) 24 else symtab_raw.entsize);
    if (symbol_entry_size < 24) return error.InvalidObject;
    const symbol_table = try checkedSlice(bytes, symtab_raw.offset, symtab_raw.size);
    if (symbol_table.len % symbol_entry_size != 0) return error.InvalidObject;
    const symbol_count = symbol_table.len / symbol_entry_size;
    const symbols = try arena.alloc(Symbol, symbol_count);
    for (symbols, 0..) |*symbol, symbol_index| {
        const offset = symbol_index * symbol_entry_size;
        const name_offset = readU32(symbol_table, offset);
        const info = symbol_table[offset + 4];
        const section_index = readU16(symbol_table, offset + 6);
        const value = readU64(symbol_table, offset + 8);
        const bind: Bind = switch (info >> 4) {
            0 => .local,
            1 => .global,
            2 => .weak,
            else => return error.UnsupportedSymbol,
        };
        const location: SymbolLocation = if (section_index == shn_undef)
            .undefined
        else if (section_index == shn_abs)
            .{ .absolute = value }
        else if (section_index == shn_common)
            return error.UnsupportedSymbol
        else if (section_index >= section_count)
            return error.InvalidObject
        else if (section_map[section_index]) |mapped|
            .{ .section = .{ .index = mapped, .offset = value } }
        else
            .dropped;
        symbol.* = .{
            .name = try stringAt(symbol_names, name_offset),
            .bind = bind,
            .tls = (info & 0xf) == 6,
            .location = location,
        };
    }

    var groups: std.ArrayList(Group) = .empty;
    for (group_sections.items) |raw| {
        if (raw.link != actual_symtab_index) return error.InvalidObject;
        if (raw.info >= symbols.len) return error.InvalidObject;
        if (raw.entsize != 4) return error.InvalidObject;
        const data = try checkedSlice(bytes, raw.offset, raw.size);
        if (data.len < 8 or data.len % 4 != 0) return error.InvalidObject;
        if (readU32(data, 0) != grp_comdat) return error.UnsupportedSection;
        const signature = symbols[raw.info].name;
        if (signature.len == 0) return error.InvalidObject;
        const count = data.len / 4 - 1;
        var members: std.ArrayList(usize) = .empty;
        var member_position: usize = 0;
        while (member_position < count) : (member_position += 1) {
            const raw_member = readU32(data, 4 + member_position * 4);
            if (raw_member == 0 or raw_member >= section_count) return error.InvalidObject;
            const member = section_map[raw_member] orelse {
                const member_header = try rawSection(bytes, section_offset, section_entry_size, raw_member);
                if (member_header.section_type == sht_rela) continue;
                return error.UnsupportedSection;
            };
            if (!sections.items[member].has_group) return error.InvalidObject;
            if (sections.items[member].in_group) return error.InvalidObject;
            sections.items[member].in_group = true;
            try members.append(arena, member);
        }
        try groups.append(arena, .{
            .signature = signature,
            .members = try members.toOwnedSlice(arena),
        });
    }
    for (sections.items) |section| {
        if (section.has_group and !section.in_group) return error.InvalidObject;
    }

    var relocations: std.ArrayList(Relocation) = .empty;
    for (rela_sections.items) |raw| {
        if (raw.info >= section_count) return error.InvalidObject;
        const target = section_map[raw.info] orelse continue;
        if (sections.items[target].kind == .bss or sections.items[target].kind == .tbss) return error.UnsupportedSection;
        const entry_size: usize = @intCast(if (raw.entsize == 0) 24 else raw.entsize);
        if (entry_size < 24) return error.InvalidObject;
        const data = try checkedSlice(bytes, raw.offset, raw.size);
        if (data.len % entry_size != 0) return error.InvalidObject;
        const count = data.len / entry_size;
        var reloc_index: usize = 0;
        while (reloc_index < count) : (reloc_index += 1) {
            const offset = reloc_index * entry_size;
            const info = readU64(data, offset + 8);
            const symbol_index = info >> 32;
            if (symbol_index >= symbols.len) return error.InvalidObject;
            try relocations.append(arena, .{
                .section_index = target,
                .offset = readU64(data, offset),
                .symbol_index = @intCast(symbol_index),
                .kind = @truncate(info),
                .addend = @bitCast(readU64(data, offset + 16)),
            });
        }
    }

    return .{
        .sections = try sections.toOwnedSlice(arena),
        .symbols = symbols,
        .relocations = try relocations.toOwnedSlice(arena),
        .groups = try groups.toOwnedSlice(arena),
    };
}

fn sectionAlignment(raw: RawSection) ParseError!u64 {
    const alignment = if (raw.alignment == 0) 1 else raw.alignment;
    if (alignment & (alignment - 1) != 0) return error.UnsupportedSection;
    return alignment;
}

fn rawSection(
    bytes: []const u8,
    section_offset: u64,
    entry_size: u64,
    index: anytype,
) ParseError!RawSection {
    const scaled = std.math.mul(u64, @as(u64, @intCast(index)), entry_size) catch return error.InvalidObject;
    const offset = std.math.add(u64, section_offset, scaled) catch return error.InvalidObject;
    const header = try checkedSlice(bytes, offset, 64);
    return .{
        .name_offset = readU32(header, 0),
        .section_type = readU32(header, 4),
        .flags = readU64(header, 8),
        .offset = readU64(header, 24),
        .size = readU64(header, 32),
        .link = readU32(header, 40),
        .info = readU32(header, 44),
        .alignment = readU64(header, 48),
        .entsize = readU64(header, 56),
    };
}

fn checkedSlice(bytes: []const u8, offset_value: u64, size_value: u64) ParseError![]const u8 {
    const offset = std.math.cast(usize, offset_value) orelse return error.InvalidObject;
    const size = std.math.cast(usize, size_value) orelse return error.InvalidObject;
    if (offset > bytes.len or size > bytes.len - offset) return error.InvalidObject;
    return bytes[offset .. offset + size];
}

fn stringAt(table: []const u8, offset_value: u32) ParseError![]const u8 {
    const offset: usize = offset_value;
    if (offset >= table.len) return error.InvalidObject;
    const end = std.mem.indexOfScalarPos(u8, table, offset, 0) orelse return error.InvalidObject;
    return table[offset..end];
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}
