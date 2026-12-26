const std = @import("std");
const elf = @import("elf.zig");
const elf_output = @import("elf_output.zig");
const resolution = @import("resolution.zig");
const runtime = @import("runtime.zig");

pub const Target = enum {
    x86_64_linux,
    aarch64_linux,
    x86_64_windows,
};

pub const Profile = enum {
    freestanding_exit_main,
    hosted_dynamic,
    shared_library,
};

pub const Format = enum { elf64 };
pub const Architecture = enum { x86_64 };
pub const OperatingSystem = enum { linux };

pub const Capabilities = struct {
    format: Format,
    architecture: Architecture,
    operating_system: OperatingSystem,
    executable: bool,
    static: bool,
    pie: bool,
    shared: bool,
    relocatable: bool,
    tls: bool,
    constructors: bool,
    archives: bool,
    weak: bool,
    comdat: bool,
    unwind: bool,
    debug: bool,
    builtin_start: bool,
    entry_symbol: []const u8,
    runtime_symbol: []const u8,
    deterministic: bool,
};

pub const Input = resolution.Input;

pub const Options = struct {
    target: Target,
    profile: Profile,
    inputs: []const Input,
};

pub const Result = struct {
    image: []const u8,
    entry: u64,
    symbols: usize,
    relocations: usize,
};

// NOTE: Profile contract: static non-PIE x86_64 Linux image whose built-in `_start` runs
// `.init_array`, calls `main`, runs `.fini_array` in reverse and exits through `exit_group`;
// archive members are selected lazily, COMDAT groups are deduplicated and static single-thread TLS is
// supported; PIE/shared linking, TLS descriptors and dynamic linking are excluded.
// Debug sections and `.eh_frame` are preserved for inspection.
pub fn capabilities(target: Target, profile: Profile) ?Capabilities {
    if (target != .x86_64_linux or profile != .freestanding_exit_main) return null;
    return .{
        .format = .elf64,
        .architecture = .x86_64,
        .operating_system = .linux,
        .executable = true,
        .static = true,
        .pie = false,
        .shared = false,
        .relocatable = false,
        .tls = true,
        .constructors = true,
        .archives = true,
        .weak = true,
        .comdat = true,
        .unwind = false,
        .debug = true,
        .builtin_start = true,
        .entry_symbol = "_start",
        .runtime_symbol = "main",
        .deterministic = true,
    };
}

const image_base: u64 = 0x400000;
const first_content_offset: u64 = 0x200;
const page_size: u64 = 0x1000;
const max_image_bytes: u64 = 64 * 1024 * 1024;

const Resolved = struct {
    address: u64,
    weak: bool,
    tls_offset: ?u64 = null,
};

const Layout = struct {
    first_end: u64,
    data_file_offset: u64,
    file_data_end: u64,
    second_filesz: u64,
    second_memsz: u64,
    got_offset: u64 = 0,
    got_count: usize = 0,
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
};

pub fn link(arena: std.mem.Allocator, options: Options) !Result {
    const caps = capabilities(options.target, options.profile) orelse {
        if (options.target != .x86_64_linux) return error.UnsupportedTarget;
        return error.UnsupportedProfile;
    };
    const objects = try resolution.select(arena, options.inputs, caps.runtime_symbol);

    var outputs: std.ArrayList(elf_output.Section) = .empty;
    var layout = try layoutImage(arena, objects, &outputs);
    const image = try arena.alloc(u8, @intCast(layout.total_size));
    @memset(image, 0);
    const runtime_offset: u64 = first_content_offset;
    @memcpy(image[runtime_offset..][0..runtime.code.len], &runtime.code);

    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .bss or section.kind == .tbss or section.discarded) continue;
            const length: usize = @intCast(section.copy_size);
            const offset: usize = @intCast(section.out_offset);
            if (offset > image.len or length > image.len - offset) return error.ImageTooLarge;
            @memcpy(image[offset..][0..length], section.data[0..length]);
        }
    }

    var globals: std.StringHashMapUnmanaged(Resolved) = .empty;
    for (objects) |*object| {
        for (object.symbols) |symbol| {
            if (symbol.bind == .local) continue;
            if (try symbolIsDiscarded(object, symbol)) continue;
            var address: u64 = undefined;
            var tls_offset: ?u64 = null;
            switch (symbol.location) {
                .undefined, .dropped => continue,
                .absolute => |value| address = value,
                .section => |location| {
                    if (location.index >= object.sections.len) return error.InvalidObject;
                    const section = &object.sections[location.index];
                    address = try symbolAddress(section, location.offset);
                    if (section.kind == .tdata or section.kind == .tbss or symbol.tls) {
                        tls_offset = try addU64(section.tls_offset, location.offset);
                    }
                },
            }
            const weak = symbol.bind == .weak;
            const entry = try globals.getOrPut(arena, symbol.name);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .address = address, .weak = weak, .tls_offset = tls_offset };
            } else if (entry.value_ptr.weak and !weak) {
                entry.value_ptr.* = .{ .address = address, .weak = weak, .tls_offset = tls_offset };
            } else if (!entry.value_ptr.weak and !weak) {
                return error.DuplicateSymbol;
            }
        }
    }
    if (globals.contains(caps.entry_symbol)) return error.DuplicateSymbol;
    const runtime_symbol = globals.get(caps.runtime_symbol) orelse return error.UndefinedSymbol;

    var relocation_count: usize = 0;
    var got_index: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[relocation.section_index];
            if (section.discarded) continue;
            const width: u64 = switch (relocation.kind) {
                elf.r_x86_64_none => continue,
                elf.r_x86_64_64 => 8,
                elf.r_x86_64_pc32,
                elf.r_x86_64_plt32,
                elf.r_x86_64_32,
                elf.r_x86_64_32s,
                elf.r_x86_64_gotpcrel,
                elf.r_x86_64_gotpcrelx,
                elf.r_x86_64_rex_gotpcrelx,
                elf.r_x86_64_gottpoff,
                elf.r_x86_64_tpoff32,
                => 4,
                elf.r_x86_64_tpoff64 => 8,
                else => return error.UnsupportedRelocation,
            };
            if (relocation.offset > section.copy_size or width > section.copy_size - relocation.offset) {
                return error.InvalidRelocation;
            }
            const patch_offset_u64 = try addU64(section.out_offset, relocation.offset);
            if (patch_offset_u64 > image.len or width > image.len - patch_offset_u64) {
                return error.InvalidRelocation;
            }
            const target_offset: usize = @intCast(patch_offset_u64);
            const patch_addr = try addU64(section.out_addr, relocation.offset);
            const is_tls = isTlsRelocation(relocation.kind);
            const symbol_address = try resolveSymbol(object, relocation.symbol_index, &globals, is_tls);
            const addend: i128 = relocation.addend;
            switch (relocation.kind) {
                elf.r_x86_64_64 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u64)) return error.InvalidRelocation;
                    std.mem.writeInt(u64, image[target_offset..][0..8], @intCast(value), .little);
                },
                elf.r_x86_64_pc32, elf.r_x86_64_plt32 => {
                    const value = @as(i128, symbol_address) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_32 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u32)) return error.InvalidRelocation;
                    std.mem.writeInt(u32, image[target_offset..][0..4], @intCast(value), .little);
                },
                elf.r_x86_64_32s => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_tpoff32 => {
                    const value = @as(i128, symbol_address) + addend - @as(i128, layout.tls_block_size);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_tpoff64 => {
                    const value = @as(i128, symbol_address) + addend - @as(i128, layout.tls_block_size);
                    if (value < std.math.minInt(i64) or value > std.math.maxInt(i64)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u64, image[target_offset..][0..8], @bitCast(@as(i64, @intCast(value))), .little);
                },
                elf.r_x86_64_gottpoff => {
                    if (got_index >= layout.got_count) return error.InvalidRelocation;
                    const slot_offset_u64 = try addU64(layout.got_offset, @as(u64, @intCast(got_index)) * 8);
                    if (slot_offset_u64 + 8 > image.len) return error.InvalidRelocation;
                    const offset_value = @as(i128, symbol_address) - @as(i128, layout.tls_block_size);
                    if (offset_value < std.math.minInt(i64) or offset_value > std.math.maxInt(i64)) {
                        return error.InvalidRelocation;
                    }
                    const slot_offset: usize = @intCast(slot_offset_u64);
                    std.mem.writeInt(u64, image[slot_offset..][0..8], @bitCast(@as(i64, @intCast(offset_value))), .little);
                    const slot_addr = try addU64(image_base, layout.got_offset + @as(u64, @intCast(got_index)) * 8);
                    const value = @as(i128, slot_addr) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                    got_index += 1;
                },
                elf.r_x86_64_gotpcrel, elf.r_x86_64_gotpcrelx, elf.r_x86_64_rex_gotpcrelx => {
                    if (got_index >= layout.got_count) return error.InvalidRelocation;
                    const slot_offset_u64 = try addU64(layout.got_offset, @as(u64, @intCast(got_index)) * 8);
                    if (slot_offset_u64 + 8 > image.len) return error.InvalidRelocation;
                    const slot_offset: usize = @intCast(slot_offset_u64);
                    std.mem.writeInt(u64, image[slot_offset..][0..8], symbol_address, .little);
                    const slot_addr = try addU64(image_base, layout.got_offset + @as(u64, @intCast(got_index)) * 8);
                    const value = @as(i128, slot_addr) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                    got_index += 1;
                },
                else => unreachable,
            }
            relocation_count += 1;
        }
    }
    if (got_index != layout.got_count) return error.InvalidRelocation;

    const runtime_addr = try addU64(image_base, runtime_offset);
    try runtime.patch(image, image_base, runtime_offset, .{
        .tp = layout.tls_tp,
        .init_start = layout.init_start,
        .init_end = layout.init_end,
        .main = runtime_symbol.address,
        .fini_end = layout.fini_end,
        .fini_start = layout.fini_start,
    });

    elf_output.write(
        image,
        image_base,
        runtime_addr,
        layout.first_end,
        layout.data_file_offset,
        layout.second_filesz,
        layout.second_memsz,
        if (layout.tls_memsz > 0) .{
            .offset = layout.tls_offset,
            .filesz = layout.tls_filesz,
            .memsz = layout.tls_memsz,
            .alignment = layout.tls_alignment,
        } else null,
        outputs.items,
        layout.shstrtab_index,
        @intCast(layout.shstrtab_offset),
        @intCast(layout.headers_offset),
    );
    _ = &layout;
    return .{
        .image = image,
        .entry = runtime_addr,
        .symbols = globals.count(),
        .relocations = relocation_count,
    };
}

fn layoutImage(
    arena: std.mem.Allocator,
    objects: []elf.Object,
    outputs: *std.ArrayList(elf_output.Section),
) !Layout {
    var cursor: u64 = first_content_offset;
    const runtime_offset = cursor;
    cursor = try addU64(cursor, runtime.code.len);
    const text_start = runtime_offset;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .text and !section.discarded) cursor = try placeLoaded(section, cursor);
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
            cursor = try placeLoaded(section, cursor);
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
            const aligned = try alignUpAddressAndPlace(section, cursor, section.copy_size);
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
            cursor = try placeLoaded(section, cursor);
        }
    }
    if (has_data) {
        _ = try appendOutput(arena, outputs, ".data", 1, 3, image_base + data_start, data_start, cursor - data_start, 16, 0);
    }

    var got_count: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            if (object.sections[relocation.section_index].discarded) continue;
            if (isGotRelocation(relocation.kind)) got_count += 1;
        }
    }
    var got_offset: u64 = 0;
    if (got_count > 0) {
        got_offset = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
        cursor = try addU64(got_offset, @as(u64, @intCast(got_count)) * 8);
        _ = try appendOutput(arena, outputs, ".got", 1, 3, image_base + got_offset, got_offset, @as(u64, @intCast(got_count)) * 8, 8, 0);
    }

    var init_start: u64 = 0;
    var init_end: u64 = 0;
    if (hasKind(objects, .init_array)) {
        init_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
        cursor = init_start;
        for (objects) |*object| {
            for (object.sections) |*section| {
                if (section.kind == .init_array and !section.discarded) cursor = try placeLoaded(section, cursor);
            }
        }
        init_end = cursor;
        _ = try appendOutput(arena, outputs, ".init_array", 14, 3, image_base + init_start, init_start, init_end - init_start, 8, 8);
    }

    var fini_start: u64 = 0;
    var fini_end: u64 = 0;
    if (hasKind(objects, .fini_array)) {
        fini_start = alignUpU64(cursor, 8) catch return error.ImageTooLarge;
        cursor = fini_start;
        for (objects) |*object| {
            for (object.sections) |*section| {
                if (section.kind == .fini_array and !section.discarded) cursor = try placeLoaded(section, cursor);
            }
        }
        fini_end = cursor;
        _ = try appendOutput(arena, outputs, ".fini_array", 15, 3, image_base + fini_start, fini_start, fini_end - fini_start, 8, 8);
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
                cursor = try placeLoaded(section, cursor);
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
                tbss_cursor = try placeTlsBss(section, tbss_cursor, tls_start);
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
            bss_cursor = try placeBss(section, bss_cursor);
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

fn placeLoaded(section: *elf.Section, cursor: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = offset;
    return offset + section.size;
}

fn alignUpAddressAndPlace(section: *elf.Section, cursor: u64, size: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = offset;
    return offset + size;
}

fn placeBss(section: *elf.Section, cursor: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = alignUpU64(min_addr, section.alignment) catch return error.ImageTooLarge;
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = 0;
    return offset + section.size;
}

fn placeTlsBss(section: *elf.Section, cursor: u64, tls_start: u64) !u64 {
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

fn symbolIsDiscarded(object: *const elf.Object, symbol: elf.Symbol) !bool {
    return switch (symbol.location) {
        .section => |location| blk: {
            if (location.index >= object.sections.len) return error.InvalidObject;
            break :blk object.sections[location.index].discarded;
        },
        else => false,
    };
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

fn isTlsRelocation(kind: u32) bool {
    return kind == elf.r_x86_64_tpoff32 or
        kind == elf.r_x86_64_tpoff64 or
        kind == elf.r_x86_64_gottpoff;
}

fn symbolAddress(section: *const elf.Section, offset: u64) !u64 {
    if (offset > section.size) return error.InvalidObject;
    if (section.kind == .debug) return addU64(section.debug_base, offset);
    return addU64(section.out_addr, offset);
}

fn resolveSymbol(
    object: *const elf.Object,
    symbol_index: u32,
    globals: *const std.StringHashMapUnmanaged(Resolved),
    want_tls: bool,
) !u64 {
    if (symbol_index >= object.symbols.len) return error.InvalidObject;
    const symbol = object.symbols[symbol_index];
    return switch (symbol.location) {
        .absolute => |value| value,
        .section => |location| blk: {
            if (location.index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[location.index];
            if (section.discarded) {
                if (symbol.bind == .local) return error.UnsupportedSection;
                if (globals.get(symbol.name)) |resolved| {
                    if (want_tls) break :blk resolved.tls_offset orelse return error.UnsupportedRelocation;
                    break :blk resolved.address;
                }
                if (symbol.bind == .weak) break :blk 0;
                return error.UndefinedSymbol;
            }
            if (want_tls) {
                if (section.kind != .tdata and section.kind != .tbss) return error.UnsupportedRelocation;
                if (location.offset > section.size) return error.InvalidObject;
                break :blk try addU64(section.tls_offset, location.offset);
            }
            break :blk try symbolAddress(section, location.offset);
        },
        .undefined => blk: {
            if (symbol.bind == .local) return error.UndefinedSymbol;
            if (globals.get(symbol.name)) |resolved| {
                if (want_tls) break :blk resolved.tls_offset orelse return error.UnsupportedRelocation;
                break :blk resolved.address;
            }
            if (symbol.bind == .weak) break :blk 0;
            return error.UndefinedSymbol;
        },
        .dropped => return error.UnsupportedSection,
    };
}

fn addU64(a: u64, b: anytype) !u64 {
    const converted: u64 = @intCast(b);
    return std.math.add(u64, a, converted) catch error.ImageTooLarge;
}

fn alignUpU64(value: u64, alignment: u64) !u64 {
    if (alignment <= 1) return value;
    const padded = std.math.add(u64, value, alignment - 1) catch return error.ImageTooLarge;
    return padded & ~(alignment - 1);
}
