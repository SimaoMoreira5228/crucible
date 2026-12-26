const std = @import("std");
const elf = @import("elf.zig");
const elf_output = @import("elf_output.zig");
const resolution = @import("resolution.zig");
const runtime = @import("runtime.zig");
const layout_mod = @import("layout.zig");
const Layout = layout_mod.Layout;
const first_content_offset = layout_mod.first_content_offset;
const addU64 = layout_mod.addU64;
const alignUpU64 = layout_mod.alignUpU64;

pub const Target = enum {
    x86_64_linux,
    aarch64_linux,
    x86_64_windows,
};

pub const Profile = enum {
    freestanding_exit_main,
    static_pie_exit_main,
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

// NOTE: Profile contract: static x86_64 Linux image whose built-in `_start` runs `.init_array`,
// calls `main`, runs `.fini_array` in reverse and exits through `exit_group`; archive members are
// selected lazily, COMDAT groups are deduplicated and both profiles support static single-thread
// TLS, including x86_64 TLS descriptors and general-dynamic TLS. The PIE profile is
// base-independent. Shared linking
// and dynamic loading are excluded. Debug sections and `.eh_frame` are preserved.
pub fn capabilities(target: Target, profile: Profile) ?Capabilities {
    if (target != .x86_64_linux) return null;
    return switch (profile) {
        .freestanding_exit_main => .{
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
        },
        .static_pie_exit_main => .{
            .format = .elf64,
            .architecture = .x86_64,
            .operating_system = .linux,
            .executable = true,
            .static = true,
            .pie = true,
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
        },
        .hosted_dynamic, .shared_library => null,
    };
}

const Resolved = struct {
    address: u64,
    weak: bool,
    tls_offset: ?u64 = null,
};

pub fn link(arena: std.mem.Allocator, options: Options) !Result {
    const caps = capabilities(options.target, options.profile) orelse {
        if (options.target != .x86_64_linux) return error.UnsupportedTarget;
        return error.UnsupportedProfile;
    };
    const pie = options.profile == .static_pie_exit_main;
    const base: u64 = if (pie) 0 else 0x400000;
    const objects = try resolution.select(arena, options.inputs, caps.runtime_symbol);

    var outputs: std.ArrayList(elf_output.Section) = .empty;
    var layout = try layout_mod.build(arena, objects, &outputs, base, pie);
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
    const runtime_addr = try addU64(base, runtime_offset);
    const tls_get_addr_addr = try addU64(runtime_addr, runtime.tls_get_addr_offset);
    const tls_get_addr_entry = try globals.getOrPut(arena, "__tls_get_addr");
    if (tls_get_addr_entry.found_existing) return error.DuplicateSymbol;
    tls_get_addr_entry.value_ptr.* = .{ .address = tls_get_addr_addr, .weak = false };
    if (globals.contains(caps.entry_symbol)) return error.DuplicateSymbol;
    const runtime_symbol = globals.get(caps.runtime_symbol) orelse return error.UndefinedSymbol;

    var relocation_count: usize = 0;
    var got_index: usize = 0;
    var tlsdesc_index: usize = 0;
    var tlsgd_index: usize = 0;
    var relative_count: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[relocation.section_index];
            if (section.discarded) continue;
            const width: u64 = switch (relocation.kind) {
                elf.r_x86_64_none, elf.r_x86_64_tlsdesc_call => continue,
                elf.r_x86_64_64 => 8,
                elf.r_x86_64_pc32,
                elf.r_x86_64_plt32,
                elf.r_x86_64_32,
                elf.r_x86_64_32s,
                elf.r_x86_64_gotpcrel,
                elf.r_x86_64_gotpcrelx,
                elf.r_x86_64_rex_gotpcrelx,
                elf.r_x86_64_gottpoff,
                elf.r_x86_64_gotpc32_tlsdesc,
                elf.r_x86_64_tlsgd,
                elf.r_x86_64_tlsld,
                elf.r_x86_64_dtpoff32,
                elf.r_x86_64_tpoff32,
                => 4,
                elf.r_x86_64_dtpoff64, elf.r_x86_64_tpoff64 => 8,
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
                    const stored: u64 = @intCast(value);
                    std.mem.writeInt(u64, image[target_offset..][0..8], stored, .little);
                    if (pie and section.kind != .debug and stored != 0) {
                        if (!layout_mod.isWritableRelativeKind(section.kind)) return error.UnsupportedRelocation;
                        try layout_mod.appendRelative(image, layout, &relative_count, try addU64(section.out_addr, relocation.offset), stored);
                    }
                },
                elf.r_x86_64_pc32, elf.r_x86_64_plt32 => {
                    const value = @as(i128, symbol_address) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_32 => {
                    if (pie and section.kind != .debug) return error.UnsupportedRelocation;
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u32)) return error.InvalidRelocation;
                    std.mem.writeInt(u32, image[target_offset..][0..4], @intCast(value), .little);
                },
                elf.r_x86_64_32s => {
                    if (pie and section.kind != .debug) return error.UnsupportedRelocation;
                    const value = @as(i128, symbol_address) + addend;
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_tlsgd, elf.r_x86_64_tlsld => {
                    if (tlsgd_index >= layout.tlsgd_count) return error.InvalidRelocation;
                    const entry_offset_u64 = try addU64(
                        layout.tlsgd_offset,
                        @as(u64, @intCast(tlsgd_index)) * 16,
                    );
                    if (entry_offset_u64 + 16 > image.len) return error.InvalidRelocation;
                    const entry_addr = try addU64(
                        base,
                        try addU64(layout.tlsgd_offset, @as(u64, @intCast(tlsgd_index)) * 16),
                    );
                    const entry_offset: usize = @intCast(entry_offset_u64);
                    std.mem.writeInt(u64, image[entry_offset..][0..8], 1, .little);
                    const module_offset: u64 = if (relocation.kind == elf.r_x86_64_tlsgd) symbol_address else 0;
                    std.mem.writeInt(u64, image[entry_offset + 8 ..][0..8], module_offset, .little);
                    const value = @as(i128, entry_addr) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                    tlsgd_index += 1;
                },
                elf.r_x86_64_dtpoff32 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_dtpoff64 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u64)) return error.InvalidRelocation;
                    std.mem.writeInt(u64, image[target_offset..][0..8], @intCast(value), .little);
                },
                elf.r_x86_64_gotpc32_tlsdesc => {
                    if (tlsdesc_index >= layout.tlsdesc_count) return error.InvalidRelocation;
                    const descriptor_offset_u64 = try addU64(
                        layout.tlsdesc_offset,
                        @as(u64, @intCast(tlsdesc_index)) * 16,
                    );
                    if (descriptor_offset_u64 + 16 > image.len) return error.InvalidRelocation;
                    const descriptor_addr = try addU64(
                        base,
                        try addU64(layout.tlsdesc_offset, @as(u64, @intCast(tlsdesc_index)) * 16),
                    );
                    const resolver_addr = try addU64(runtime_addr, runtime.resolver_offset);
                    const offset_value = @as(i128, symbol_address) - @as(i128, layout.tls_block_size);
                    if (offset_value < std.math.minInt(i64) or offset_value > std.math.maxInt(i64)) {
                        return error.InvalidRelocation;
                    }
                    const descriptor_offset: usize = @intCast(descriptor_offset_u64);
                    std.mem.writeInt(u64, image[descriptor_offset..][0..8], resolver_addr, .little);
                    std.mem.writeInt(
                        u64,
                        image[descriptor_offset + 8 ..][0..8],
                        @bitCast(@as(i64, @intCast(offset_value))),
                        .little,
                    );
                    if (pie) {
                        try layout_mod.appendRelative(image, layout, &relative_count, descriptor_addr, resolver_addr);
                    }
                    const value = @as(i128, descriptor_addr) + addend - @as(i128, patch_addr);
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) {
                        return error.InvalidRelocation;
                    }
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                    tlsdesc_index += 1;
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
                    const slot_addr = try addU64(base, layout.got_offset + @as(u64, @intCast(got_index)) * 8);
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
                    const slot_addr = try addU64(base, layout.got_offset + @as(u64, @intCast(got_index)) * 8);
                    if (pie and symbol_address != 0) {
                        try layout_mod.appendRelative(image, layout, &relative_count, slot_addr, symbol_address);
                    }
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
    if (got_index != layout.got_count or
        tlsdesc_index != layout.tlsdesc_count or
        tlsgd_index != layout.tlsgd_count)
    {
        return error.InvalidRelocation;
    }

    if (relative_count > std.math.maxInt(u32)) return error.InvalidRelocation;
    try runtime.patch(image, base, runtime_offset, .{
        .tp = layout.tls_tp,
        .tls_block_size = layout.tls_block_size,
        .rela_count = @intCast(relative_count),
        .rela_address = if (pie and layout.rela_capacity > 0) try addU64(base, layout.rela_offset) else 0,
        .init_start = layout.init_start,
        .init_end = layout.init_end,
        .main = runtime_symbol.address,
        .fini_end = layout.fini_end,
        .fini_start = layout.fini_start,
    });

    elf_output.write(
        image,
        base,
        if (pie) 3 else 2,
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

fn symbolIsDiscarded(object: *const elf.Object, symbol: elf.Symbol) !bool {
    return switch (symbol.location) {
        .section => |location| blk: {
            if (location.index >= object.sections.len) return error.InvalidObject;
            break :blk object.sections[location.index].discarded;
        },
        else => false,
    };
}

fn isTlsRelocation(kind: u32) bool {
    return kind == elf.r_x86_64_dtpoff32 or
        kind == elf.r_x86_64_dtpoff64 or
        kind == elf.r_x86_64_tpoff32 or
        kind == elf.r_x86_64_tpoff64 or
        kind == elf.r_x86_64_gottpoff or
        kind == elf.r_x86_64_gotpc32_tlsdesc or
        kind == elf.r_x86_64_tlsgd or
        kind == elf.r_x86_64_tlsld;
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
