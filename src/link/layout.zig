const std = @import("std");
const elf = @import("elf.zig");
const elf_output = @import("elf_output.zig");
const runtime = @import("runtime.zig");

pub const first_content_offset: u64 = 0x200;
const page_size: u64 = 0x1000;
const max_image_bytes: u64 = 64 * 1024 * 1024;

pub const Layout = struct {
    first_end: u64,
    data_file_offset: u64,
    file_data_end: u64,
    second_filesz: u64,
    second_memsz: u64,
    got_offset: u64 = 0,
    got_count: usize = 0,
    tlsdesc_offset: u64 = 0,
    tlsdesc_count: usize = 0,
    tlsgd_offset: u64 = 0,
    tlsgd_count: usize = 0,
    init_start: u64 = 0,
    init_end: u64 = 0,
    fini_start: u64 = 0,
    fini_end: u64 = 0,
    shstrtab_index: usize = 0,
    shstrtab_offset: u64 = 0,
    headers_offset: u64 = 0,
    total_size: u64 = 0,
    tls_offset: u64 = 0,
    tls_filesz: u64 = 0,
    tls_memsz: u64 = 0,
    tls_alignment: u64 = 1,
    tls_block_size: u64 = 0,
    tls_tp: u64 = 0,
    rela_offset: u64 = 0,
    rela_capacity: usize = 0,
};

pub fn build(
    arena: std.mem.Allocator,
    objects: []elf.Object,
    outputs: *std.ArrayList(elf_output.Section),
    base: u64,
    pie: bool,
) !Layout {
    const image_base = base;
    var cursor: u64 = first_content_offset;
    const runtime_offset = cursor;
    cursor = try addU64(cursor, runtime.code.len);
    const text_start = runtime_offset;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .text and !section.discarded) cursor = try placeLoaded(section, cursor, image_base);
        }
    }
    const text_end = cursor;
    _ = try appendOutput(arena, outputs, ".text", 1, 6, image_base + text_start, text_start, text_end - text_start, 16, 0);

    const rodata_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
    cursor = rodata_start;
    var has_rodata = false;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind != .rodata or section.discarded) continue;
            has_rodata = true;
            cursor = try placeLoaded(section, cursor, image_base);
        }
    }
    if (has_rodata) {
        _ = try appendOutput(arena, outputs, ".rodata", 1, 2, image_base + rodata_start, rodata_start, cursor - rodata_start, 8, 0);
    }

    const eh_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
    cursor = eh_start;
    var has_eh = false;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind != .eh_frame or section.discarded) continue;
            has_eh = true;
            section.copy_size = trimmedEhSize(section);
            const aligned = try alignUpAddressAndPlace(section, cursor, section.copy_size, image_base);
            cursor = aligned;
        }
    }
    if (has_eh) {
        cursor = try addU64(cursor, 4);
        _ = try appendOutput(arena, outputs, ".eh_frame", 1, 2, image_base + eh_start, eh_start, cursor - eh_start, 8, 0);
    }
    const first_end = cursor;

    const data_file_offset = alignUpU64(first_end, page_size) catch return error.ImageTooLarge;
    cursor = data_file_offset;
    const data_start = cursor;
    var has_data = false;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind != .data or section.discarded) continue;
            has_data = true;
            cursor = try placeLoaded(section, cursor, image_base);
        }
    }
    if (has_data) {
        _ = try appendOutput(arena, outputs, ".data", 1, 3, image_base + data_start, data_start, cursor - data_start, 16, 0);
    }

    var got_count: usize = 0;
    var tlsdesc_count: usize = 0;
    var tlsgd_count: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            if (object.sections[relocation.section_index].discarded) continue;
            if (isGotRelocation(relocation.kind)) got_count += 1;
            if (relocation.kind == elf.r_x86_64_gotpc32_tlsdesc) tlsdesc_count += 1;
            if (relocation.kind == elf.r_x86_64_tlsgd or relocation.kind == elf.r_x86_64_tlsld) tlsgd_count += 1;
        }
    }
    var got_offset: u64 = 0;
    var tlsdesc_offset: u64 = 0;
    var tlsgd_offset: u64 = 0;
    if (got_count > 0 or tlsdesc_count > 0 or tlsgd_count > 0) {
        got_offset = alignUpU64(cursor, 16) catch return error.ImageTooLarge;
        var got_end = try addU64(got_offset, @as(u64, @intCast(got_count)) * 8);
        if (tlsdesc_count > 0) {
            tlsdesc_offset = alignUpU64(got_end, 16) catch return error.ImageTooLarge;
            got_end = try addU64(tlsdesc_offset, @as(u64, @intCast(tlsdesc_count)) * 16);
        }
        if (tlsgd_count > 0) {
            tlsgd_offset = alignUpU64(got_end, 16) catch return error.ImageTooLarge;
            got_end = try addU64(tlsgd_offset, @as(u64, @intCast(tlsgd_count)) * 16);
        }
        cursor = got_end;
        _ = try appendOutput(arena, outputs, ".got", 1, 3, image_base + got_offset, got_offset, got_end - got_offset, 16, 0);
    }

    var init_start: u64 = 0;
    var init_end: u64 = 0;
    if (hasKind(objects, .init_array)) {
        init_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
        init_end = try placeByPriority(arena, objects, .init_array, init_start, image_base);
        cursor = init_end;
        _ = try appendOutput(arena, outputs, ".init_array", 14, 3, image_base + init_start, init_start, init_end - init_start, 8, 8);
    }

    var fini_start: u64 = 0;
    var fini_end: u64 = 0;
    if (hasKind(objects, .fini_array)) {
        fini_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
        fini_end = try placeByPriority(arena, objects, .fini_array, fini_start, image_base);
        cursor = fini_end;
        _ = try appendOutput(arena, outputs, ".fini_array", 15, 3, image_base + fini_start, fini_start, fini_end - fini_start, 8, 8);
    }

    var rela_offset: u64 = 0;
    var rela_capacity: usize = 0;
    if (pie) {
        rela_capacity = try relativeCapacity(objects);
        if (rela_capacity > 0) {
            rela_offset = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
            const rela_bytes = try mulU64(@intCast(rela_capacity), 24);
            cursor = try addU64(rela_offset, rela_bytes);
            _ = try appendOutput(arena, outputs, ".rela.dyn", 4, 2, image_base + rela_offset, rela_offset, rela_bytes, 8, 24);
        }
    }

    var tls_align: u64 = 8;
    var has_tdata = false;
    var has_tbss = false;
    for (objects) |*object| {
        for (object.sections) |section| {
            if (section.discarded) continue;
            if (section.kind == .tdata) has_tdata = true;
            if (section.kind == .tbss) has_tbss = true;
            if (section.kind == .tdata or section.kind == .tbss) {
                tls_align = @max(tls_align, section.alignment);
            }
        }
    }
    if (tls_align > max_image_bytes) return error.ImageTooLarge;
    const has_tls = has_tdata or has_tbss;
    var tls_start: u64 = 0;
    var tdata_end: u64 = 0;
    var file_data_end: u64 = 0;
    if (has_tdata) {
        tls_start = alignUpU64(cursor, tls_align) catch return error.ImageTooLarge;
        cursor = tls_start;
        for (objects) |*object| {
            for (object.sections) |*section| {
                if (section.kind != .tdata or section.discarded) continue;
                cursor = try placeLoaded(section, cursor, image_base);
                section.tls_offset = section.out_addr - (image_base + tls_start);
            }
        }
        tdata_end = cursor;
        file_data_end = if (tdata_end == data_file_offset) data_file_offset + 1 else tdata_end;
    } else if (has_tbss) {
        const base_end = if (cursor == data_file_offset) data_file_offset + 1 else cursor;
        tls_start = alignUpU64(base_end, tls_align) catch return error.ImageTooLarge;
        tdata_end = tls_start;
        file_data_end = tls_start;
        cursor = tls_start;
    } else {
        file_data_end = if (cursor == data_file_offset) data_file_offset + 1 else cursor;
    }
    if (file_data_end > max_image_bytes) return error.ImageTooLarge;

    const tbss_start = if (has_tbss)
        alignUpU64(file_data_end, tls_align) catch return error.ImageTooLarge
    else
        file_data_end;
    var tbss_end = tbss_start;
    if (has_tbss) {
        var tbss_cursor = tbss_start;
        for (objects) |*object| {
            for (object.sections) |*section| {
                if (section.kind != .tbss or section.discarded) continue;
                tbss_cursor = try placeTlsBss(section, tbss_cursor, tls_start, image_base);
            }
        }
        tbss_end = tbss_cursor;
    }
    const tls_end = if (has_tbss) tbss_end else tdata_end;
    const tls_memsz = if (has_tls) tls_end - tls_start else 0;
    const tls_block_size = if (has_tls) alignUpU64(tls_memsz, tls_align) catch return error.ImageTooLarge else 0;
    const tls_tp_offset = try addU64(tls_start, tls_block_size);
    const tls_tp = if (has_tls) try addU64(image_base, tls_tp_offset) else 0;
    if (has_tdata) {
        _ = try appendOutput(arena, outputs, ".tdata", 1, 0x403, image_base + tls_start, tls_start, tdata_end - tls_start, tls_align, 0);
    }
    if (has_tbss) {
        _ = try appendOutput(arena, outputs, ".tbss", 8, 0x403, image_base + tbss_start, file_data_end, tbss_end - tbss_start, tls_align, 0);
    }

    const bss_start = if (has_tls)
        alignUpU64(tls_tp_offset + 8, 8) catch return error.ImageTooLarge
    else
        alignUpU64(file_data_end, 8) catch return error.ImageTooLarge;
    var bss_cursor = bss_start;
    var has_bss = false;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind != .bss or section.discarded) continue;
            has_bss = true;
            bss_cursor = try placeBss(section, bss_cursor, image_base);
        }
    }
    if (has_bss) {
        _ = try appendOutput(arena, outputs, ".bss", 8, 3, image_base + bss_start, file_data_end, bss_cursor - bss_start, 8, 0);
    }
    const second_filesz = file_data_end - data_file_offset;
    var memory_end = if (has_tls) try addU64(tls_tp_offset, 8) else file_data_end;
    if (has_bss) memory_end = @max(memory_end, bss_cursor);
    const second_memsz = memory_end - data_file_offset;

    var debug_names: std.ArrayList([]const u8) = .empty;
    for (objects) |*object| {
        for (object.sections) |section| {
            if (section.kind != .debug or section.discarded) continue;
            var found = false;
            for (debug_names.items) |name| {
                if (std.mem.eql(u8, name, section.name)) found = true;
            }
            if (!found) try debug_names.append(arena, section.name);
        }
    }
    cursor = file_data_end;
    for (debug_names.items) |name| {
        const output_index = try appendOutput(arena, outputs, name, 1, 0, 0, cursor, 0, 1, 0);
        var local_cursor: u64 = 0;
        for (objects) |*object| {
            for (object.sections) |*section| {
                if (section.kind != .debug or section.discarded or !std.mem.eql(u8, section.name, name)) continue;
                local_cursor = alignUpU64(local_cursor, section.alignment) catch return error.ImageTooLarge;
                section.debug_base = local_cursor;
                section.out_offset = cursor + local_cursor;
                section.out_addr = 0;
                local_cursor = try addU64(local_cursor, section.copy_size);
            }
        }
        outputs.items[output_index].size = local_cursor;
        cursor = try addU64(cursor, local_cursor);
    }

    const shstrtab_index = try appendOutput(arena, outputs, ".shstrtab", 3, 0, 0, cursor, 0, 1, 0);
    var shstrtab_size: u64 = 1;
    for (outputs.items) |section| {
        shstrtab_size = try addU64(shstrtab_size, section.name.len + 1);
    }
    const shstrtab_offset = cursor;
    outputs.items[shstrtab_index].offset = shstrtab_offset;
    outputs.items[shstrtab_index].size = shstrtab_size;
    cursor = try addU64(cursor, shstrtab_size);
    const headers_offset = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
    const total_size = try addU64(headers_offset, @as(u64, @intCast(outputs.items.len + 1)) * 64);
    if (total_size > max_image_bytes) return error.ImageTooLarge;

    return .{
        .first_end = first_end,
        .data_file_offset = data_file_offset,
        .file_data_end = file_data_end,
        .second_filesz = second_filesz,
        .second_memsz = second_memsz,
        .got_offset = got_offset,
        .got_count = got_count,
        .tlsdesc_offset = tlsdesc_offset,
        .tlsdesc_count = tlsdesc_count,
        .tlsgd_offset = tlsgd_offset,
        .tlsgd_count = tlsgd_count,
        .init_start = if (init_end > init_start) image_base + init_start else 0,
        .init_end = if (init_end > init_start) image_base + init_end else 0,
        .fini_start = if (fini_end > fini_start) image_base + fini_start else 0,
        .fini_end = if (fini_end > fini_start) image_base + fini_end else 0,
        .shstrtab_index = shstrtab_index,
        .shstrtab_offset = shstrtab_offset,
        .headers_offset = headers_offset,
        .total_size = total_size,
        .tls_offset = if (has_tls) tls_start else 0,
        .tls_filesz = if (has_tls) tdata_end - tls_start else 0,
        .tls_memsz = tls_memsz,
        .tls_alignment = tls_align,
        .tls_block_size = tls_block_size,
        .tls_tp = tls_tp,
        .rela_offset = rela_offset,
        .rela_capacity = rela_capacity,
    };
}

fn appendOutput(
    arena: std.mem.Allocator,
    outputs: *std.ArrayList(elf_output.Section),
    name: []const u8,
    section_type: u32,
    flags: u64,
    addr: u64,
    offset: u64,
    size: u64,
    alignment: u64,
    entsize: u64,
) !usize {
    const index = outputs.items.len;
    try outputs.append(arena, .{
        .name = name,
        .section_type = section_type,
        .flags = flags,
        .addr = addr,
        .offset = offset,
        .size = size,
        .alignment = alignment,
        .entsize = entsize,
    });
    return index;
}

fn relativeCapacity(objects: []const elf.Object) !usize {
    var capacity: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[relocation.section_index];
            if (section.discarded or section.kind == .debug) continue;
            switch (relocation.kind) {
                elf.r_x86_64_64,
                elf.r_x86_64_gotpcrel,
                elf.r_x86_64_gotpcrelx,
                elf.r_x86_64_rex_gotpcrelx,
                elf.r_x86_64_gotpc32_tlsdesc,
                => capacity = std.math.add(usize, capacity, 1) catch return error.ImageTooLarge,
                else => {},
            }
        }
    }
    return capacity;
}

pub fn isWritableRelativeKind(kind: elf.SectionKind) bool {
    return switch (kind) {
        .data, .tdata, .init_array, .fini_array => true,
        else => false,
    };
}

pub fn appendRelative(
    image: []u8,
    layout: Layout,
    count: *usize,
    offset: u64,
    addend: u64,
) !void {
    if (count.* >= layout.rela_capacity) return error.InvalidRelocation;
    const scaled = std.math.mul(u64, @intCast(count.*), 24) catch return error.InvalidRelocation;
    const entry_offset_u64 = try addU64(layout.rela_offset, scaled);
    if (entry_offset_u64 > image.len or image.len - entry_offset_u64 < 24) return error.InvalidRelocation;
    const entry_offset: usize = @intCast(entry_offset_u64);
    std.mem.writeInt(u64, image[entry_offset..][0..8], offset, .little);
    std.mem.writeInt(u64, image[entry_offset + 8 ..][0..8], 8, .little);
    std.mem.writeInt(u64, image[entry_offset + 16 ..][0..8], addend, .little);
    count.* += 1;
}

fn mulU64(a: u64, b: u64) !u64 {
    return std.math.mul(u64, a, b) catch error.ImageTooLarge;
}

// NOTE: numbered array sections run in ascending order, ahead of those without a priority.
fn placeByPriority(
    arena: std.mem.Allocator,
    objects: []const elf.Object,
    kind: elf.SectionKind,
    start: u64,
    image_base: u64,
) !u64 {
    var ordered: std.ArrayList(*elf.Section) = .empty;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == kind and !section.discarded) try ordered.append(arena, section);
        }
    }
    std.mem.sort(*elf.Section, ordered.items, {}, runsBefore);

    var cursor = start;
    for (ordered.items) |section| {
        cursor = try placeLoaded(section, cursor, image_base);
    }
    return cursor;
}

fn runsBefore(_: void, left: *elf.Section, right: *elf.Section) bool {
    return priority(left.name) < priority(right.name);
}

fn priority(name: []const u8) u32 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return std.math.maxInt(u32);
    return std.fmt.parseInt(u32, name[dot + 1 ..], 10) catch std.math.maxInt(u32);
}

fn placeLoaded(section: *elf.Section, cursor: u64, image_base: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = offset;
    return offset + section.size;
}

fn alignUpAddressAndPlace(section: *elf.Section, cursor: u64, size: u64, image_base: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = offset;
    return offset + size;
}

fn placeBss(section: *elf.Section, cursor: u64, image_base: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = 0;
    return offset + section.size;
}

fn placeTlsBss(section: *elf.Section, cursor: u64, tls_start: u64, image_base: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    if (offset < tls_start) return error.InvalidObject;
    section.out_addr = aligned;
    section.out_offset = 0;
    section.tls_offset = offset - tls_start;
    return offset + section.size;
}

fn hasKind(objects: []const elf.Object, kind: elf.SectionKind) bool {
    for (objects) |object| {
        for (object.sections) |section| {
            if (section.kind == kind and !section.discarded) return true;
        }
    }
    return false;
}

fn trimmedEhSize(section: *const elf.Section) u64 {
    if (section.data.len < 4 or section.size < 4) return section.size;
    const tail = section.data[section.data.len - 4 ..];
    if (tail[0] == 0 and tail[1] == 0 and tail[2] == 0 and tail[3] == 0) return section.size - 4;
    return section.size;
}

fn isGotRelocation(kind: u32) bool {
    return kind == elf.r_x86_64_gotpcrel or
        kind == elf.r_x86_64_gotpcrelx or
        kind == elf.r_x86_64_rex_gotpcrelx or
        kind == elf.r_x86_64_gottpoff;
}

pub fn addU64(a: u64, b: anytype) !u64 {
    const converted: u64 = @intCast(b);
    return std.math.add(u64, a, converted) catch error.ImageTooLarge;
}

pub fn alignUpU64(value: u64, alignment: u64) !u64 {
    if (alignment <= 1) return value;
    const padded = std.math.add(u64, value, alignment - 1) catch return error.ImageTooLarge;
    return padded & ~(alignment - 1);
}
