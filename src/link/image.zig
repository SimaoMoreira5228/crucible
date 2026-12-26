const std = @import("std");
const elf = @import("elf.zig");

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
    unwind: bool,
    debug: bool,
    builtin_start: bool,
    entry_symbol: []const u8,
    runtime_symbol: []const u8,
    deterministic: bool,
};

pub const Options = struct {
    target: Target,
    profile: Profile,
    objects: []const []const u8,
};

pub const Result = struct {
    image: []const u8,
    entry: u64,
    symbols: usize,
    relocations: usize,
};

// NOTE: Profile contract: static non-PIE x86_64 Linux image whose built-in `_start` calls `main`
// and exits through `exit_group`; TLS, constructors, unwind/debug metadata and dynamic linking are excluded.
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
        .tls = false,
        .constructors = false,
        .unwind = false,
        .debug = false,
        .builtin_start = true,
        .entry_symbol = "_start",
        .runtime_symbol = "main",
        .deterministic = true,
    };
}

const image_base: u64 = 0x400000;
const first_content_offset: u64 = 0x100;
const page_size: u64 = 0x1000;
const max_image_bytes: u64 = 64 * 1024 * 1024;
const program_header_count: usize = 3;

const runtime_code = [_]u8{
    0x48, 0x31, 0xed,
    0x48, 0x83, 0xe4,
    0xf0, 0xe8, 0x00,
    0x00, 0x00, 0x00,
    0x89, 0xc7, 0xb8,
    0xe7, 0x00, 0x00,
    0x00, 0x0f, 0x05,
    0xf4,
};
const runtime_call_displacement: u64 = 8;

const Resolved = struct {
    address: u64,
    weak: bool,
};

pub fn link(arena: std.mem.Allocator, options: Options) !Result {
    const caps = capabilities(options.target, options.profile) orelse {
        if (options.target != .x86_64_linux) return error.UnsupportedTarget;
        return error.UnsupportedProfile;
    };
    if (options.objects.len == 0) return error.InvalidObject;
    const objects = try arena.alloc(elf.Object, options.objects.len);
    for (options.objects, objects) |bytes, *parsed| parsed.* = try elf.parse(arena, bytes);

    var cursor: u64 = first_content_offset;
    const runtime_offset = cursor;
    const runtime_addr = try addU64(image_base, runtime_offset);
    cursor = try addU64(cursor, runtime_code.len);
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .text) cursor = try placeSection(section, cursor);
        }
    }
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .rodata) cursor = try placeSection(section, cursor);
        }
    }
    const first_end = cursor;
    const data_file_offset = try alignUpU64(first_end, page_size);
    cursor = data_file_offset;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .data) cursor = try placeSection(section, cursor);
        }
    }
    const data_file_end = cursor;
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind != .bss) continue;
            const min_addr = try addU64(image_base, cursor);
            const aligned = try alignUpU64(min_addr, section.alignment);
            const offset = aligned - image_base;
            if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
            section.out_addr = aligned;
            section.out_offset = 0;
            cursor = offset + section.size;
        }
    }
    var final_file_size = data_file_end;
    if (final_file_size == data_file_offset) final_file_size += 1;
    if (final_file_size > max_image_bytes) return error.ImageTooLarge;
    const second_filesz = final_file_size - data_file_offset;
    const second_memsz = @max(second_filesz, if (cursor > data_file_offset) cursor - data_file_offset else 0);

    var globals: std.StringHashMapUnmanaged(Resolved) = .empty;
    for (objects) |*object| {
        for (object.symbols) |symbol| {
            if (symbol.bind == .local) continue;
            const address = switch (symbol.location) {
                .undefined, .dropped => continue,
                .absolute => |value| value,
                .section => |location| blk: {
                    if (location.index >= object.sections.len) return error.InvalidObject;
                    const section = &object.sections[location.index];
                    if (location.offset > section.size) return error.InvalidObject;
                    break :blk try addU64(section.out_addr, location.offset);
                },
            };
            const weak = symbol.bind == .weak;
            const entry = try globals.getOrPut(arena, symbol.name);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .address = address, .weak = weak };
            } else if (entry.value_ptr.weak and !weak) {
                entry.value_ptr.* = .{ .address = address, .weak = weak };
            } else if (!entry.value_ptr.weak and !weak) {
                return error.DuplicateSymbol;
            }
        }
    }
    if (globals.contains(caps.entry_symbol)) return error.DuplicateSymbol;
    const runtime_symbol = globals.get(caps.runtime_symbol) orelse return error.UndefinedSymbol;

    const image_length: usize = @intCast(final_file_size);
    const image = try arena.alloc(u8, image_length);
    @memset(image, 0);
    const runtime_start: usize = @intCast(runtime_offset);
    @memcpy(image[runtime_start..][0..runtime_code.len], &runtime_code);
    for (objects) |*object| {
        for (object.sections) |*section| {
            if (section.kind == .bss) continue;
            if (section.data.len != section.size) return error.InvalidObject;
            const offset: usize = @intCast(section.out_offset);
            const size: usize = @intCast(section.size);
            if (offset > image.len or size > image.len - offset) return error.ImageTooLarge;
            @memcpy(image[offset..][0..size], section.data);
        }
    }

    var relocation_count: usize = 0;
    for (objects) |*object| {
        for (object.relocations) |relocation| {
            if (relocation.section_index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[relocation.section_index];
            const width: u64 = switch (relocation.kind) {
                elf.r_x86_64_none => continue,
                elf.r_x86_64_64 => 8,
                elf.r_x86_64_pc32, elf.r_x86_64_plt32, elf.r_x86_64_32, elf.r_x86_64_32s => 4,
                else => return error.UnsupportedRelocation,
            };
            if (relocation.offset > section.size or width > section.size - relocation.offset) {
                return error.InvalidRelocation;
            }
            const patch_offset_u64 = try addU64(section.out_offset, relocation.offset);
            const patch_addr = try addU64(section.out_addr, relocation.offset);
            const symbol_address = try resolveSymbol(object, relocation.symbol_index, &globals);
            const addend: i128 = relocation.addend;
            const position: i128 = patch_addr;
            const target_offset: usize = @intCast(patch_offset_u64);
            if (target_offset > image.len or width > image.len - target_offset) return error.InvalidRelocation;
            switch (relocation.kind) {
                elf.r_x86_64_64 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u64)) return error.InvalidRelocation;
                    std.mem.writeInt(u64, image[target_offset..][0..8], @intCast(value), .little);
                },
                elf.r_x86_64_pc32, elf.r_x86_64_plt32 => {
                    const value = @as(i128, symbol_address) + addend - position;
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.InvalidRelocation;
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                elf.r_x86_64_32 => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < 0 or value > std.math.maxInt(u32)) return error.InvalidRelocation;
                    std.mem.writeInt(u32, image[target_offset..][0..4], @intCast(value), .little);
                },
                elf.r_x86_64_32s => {
                    const value = @as(i128, symbol_address) + addend;
                    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.InvalidRelocation;
                    std.mem.writeInt(u32, image[target_offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
                },
                else => unreachable,
            }
            relocation_count += 1;
        }
    }

    const call_field_addr = try addU64(runtime_addr, runtime_call_displacement);
    const call_displacement = @as(i128, runtime_symbol.address) - @as(i128, call_field_addr) - 4;
    if (call_displacement < std.math.minInt(i32) or call_displacement > std.math.maxInt(i32)) {
        return error.InvalidRelocation;
    }
    const call_field_offset: usize = @intCast(try addU64(runtime_offset, runtime_call_displacement));
    std.mem.writeInt(u32, image[call_field_offset..][0..4], @bitCast(@as(i32, @intCast(call_displacement))), .little);

    writeElfHeader(image, runtime_addr, first_end, data_file_offset, second_filesz, second_memsz);
    return .{
        .image = image,
        .entry = runtime_addr,
        .symbols = globals.count(),
        .relocations = relocation_count,
    };
}

fn placeSection(section: *elf.Section, cursor: u64) !u64 {
    if (section.alignment > max_image_bytes) return error.ImageTooLarge;
    const min_addr = try addU64(image_base, cursor);
    const aligned = try alignUpU64(min_addr, section.alignment);
    const offset = aligned - image_base;
    if (offset > max_image_bytes or section.size > max_image_bytes - offset) return error.ImageTooLarge;
    section.out_addr = aligned;
    section.out_offset = offset;
    return offset + section.size;
}

fn resolveSymbol(
    object: *const elf.Object,
    symbol_index: u32,
    globals: *const std.StringHashMapUnmanaged(Resolved),
) !u64 {
    if (symbol_index >= object.symbols.len) return error.InvalidObject;
    const symbol = object.symbols[symbol_index];
    return switch (symbol.location) {
        .absolute => |value| value,
        .section => |location| blk: {
            if (location.index >= object.sections.len) return error.InvalidObject;
            const section = &object.sections[location.index];
            if (location.offset > section.size) return error.InvalidObject;
            break :blk try addU64(section.out_addr, location.offset);
        },
        .undefined => blk: {
            if (symbol.bind == .local) return error.UndefinedSymbol;
            const resolved = globals.get(symbol.name) orelse return error.UndefinedSymbol;
            break :blk resolved.address;
        },
        .dropped => return error.UnsupportedSection,
    };
}

fn writeElfHeader(
    image: []u8,
    entry: u64,
    first_filesz: u64,
    data_offset: u64,
    data_filesz: u64,
    data_memsz: u64,
) void {
    const ident = [_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    @memcpy(image[0..16], &ident);
    std.mem.writeInt(u16, image[16..18], 2, .little);
    std.mem.writeInt(u16, image[18..20], 62, .little);
    std.mem.writeInt(u32, image[20..24], 1, .little);
    std.mem.writeInt(u64, image[24..32], entry, .little);
    std.mem.writeInt(u64, image[32..40], 64, .little);
    std.mem.writeInt(u64, image[40..48], 0, .little);
    std.mem.writeInt(u32, image[48..52], 0, .little);
    std.mem.writeInt(u16, image[52..54], 64, .little);
    std.mem.writeInt(u16, image[54..56], 56, .little);
    std.mem.writeInt(u16, image[56..58], program_header_count, .little);
    std.mem.writeInt(u16, image[58..60], 0, .little);
    std.mem.writeInt(u16, image[60..62], 0, .little);
    std.mem.writeInt(u16, image[62..64], 0, .little);

    const base = 64;
    writeProgramHeader(image, base, 1, 5, 0, image_base, first_filesz, first_filesz, page_size);
    writeProgramHeader(
        image,
        base + 56,
        1,
        6,
        data_offset,
        image_base + data_offset,
        data_filesz,
        data_memsz,
        page_size,
    );
    writeProgramHeader(image, base + 112, 0x6474e551, 6, 0, 0, 0, 0, 16);
}

fn writeProgramHeader(
    image: []u8,
    offset: usize,
    header_type: u32,
    flags: u32,
    file_offset: u64,
    virtual_address: u64,
    file_size: u64,
    memory_size: u64,
    alignment: u64,
) void {
    std.mem.writeInt(u32, image[offset..][0..4], header_type, .little);
    std.mem.writeInt(u32, image[offset + 4 ..][0..4], flags, .little);
    std.mem.writeInt(u64, image[offset + 8 ..][0..8], file_offset, .little);
    std.mem.writeInt(u64, image[offset + 16 ..][0..8], virtual_address, .little);
    std.mem.writeInt(u64, image[offset + 24 ..][0..8], virtual_address, .little);
    std.mem.writeInt(u64, image[offset + 32 ..][0..8], file_size, .little);
    std.mem.writeInt(u64, image[offset + 40 ..][0..8], memory_size, .little);
    std.mem.writeInt(u64, image[offset + 48 ..][0..8], alignment, .little);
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
