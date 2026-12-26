const std = @import("std");

pub const code = [_]u8{
    0x48, 0x8d, 0x05, 0x00, 0x00, 0x00, 0x00, 0x48,
    0x2d, 0x00, 0x00, 0x00, 0x00, 0x49, 0x89, 0xc5,
    0xb9, 0x00, 0x00, 0x00, 0x00, 0x85, 0xc9, 0x74,
    0x1f, 0x48, 0x8d, 0x1d, 0x00, 0x00, 0x00, 0x00,
    0x48, 0x8b, 0x13, 0x48, 0x01, 0xc2, 0x48, 0x8b,
    0x7b, 0x10, 0x48, 0x01, 0xc7, 0x48, 0x89, 0x3a,
    0x48, 0x83, 0xc3, 0x18, 0xff, 0xc9, 0x75, 0xe8,
    0x48, 0xbe, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x48, 0x85, 0xf6, 0x74, 0x12, 0x4c,
    0x01, 0xee, 0x48, 0x89, 0x36, 0xbf, 0x02, 0x10,
    0x00, 0x00, 0xb8, 0x9e, 0x00, 0x00, 0x00, 0x0f,
    0x05, 0x31, 0xed, 0x48, 0x83, 0xe4, 0xf0, 0x48,
    0x8d, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x48, 0x8d,
    0x2d, 0x00, 0x00, 0x00, 0x00, 0x48, 0x39, 0xeb,
    0x73, 0x10, 0x48, 0x8b, 0x03, 0x48, 0x85, 0xc0,
    0x74, 0x02, 0xff, 0xd0, 0x48, 0x83, 0xc3, 0x08,
    0xeb, 0xeb, 0x48, 0x8d, 0x05, 0x00, 0x00, 0x00,
    0x00, 0xff, 0xd0, 0x41, 0x89, 0xc4, 0x48, 0x8d,
    0x1d, 0x00, 0x00, 0x00, 0x00, 0x48, 0x8d, 0x2d,
    0x00, 0x00, 0x00, 0x00, 0x48, 0x39, 0xeb, 0x76,
    0x10, 0x48, 0x83, 0xeb, 0x08, 0x48, 0x8b, 0x03,
    0x48, 0x85, 0xc0, 0x74, 0xef, 0xff, 0xd0, 0xeb,
    0xeb, 0x44, 0x89, 0xe7, 0xb8, 0xe7, 0x00, 0x00,
    0x00, 0x0f, 0x05, 0xf4, 0xf3, 0x0f, 0x1e, 0xfa,
    0x48, 0x8b, 0x40, 0x08, 0xc3,
};

pub const resolver_offset: u64 = 188;

pub const Patch = struct {
    tp: u64,
    rela_count: u32,
    rela_address: u64,
    init_start: u64,
    init_end: u64,
    main: u64,
    fini_end: u64,
    fini_start: u64,
};

pub fn patch(image: []u8, image_base: u64, runtime_offset: u64, values: Patch) !void {
    const runtime_addr = std.math.add(u64, image_base, runtime_offset) catch return error.InvalidRelocation;
    const next_addr = std.math.add(u64, runtime_addr, 7) catch return error.InvalidRelocation;
    if (next_addr > std.math.maxInt(u32)) return error.InvalidRelocation;
    try writeImm32(image, runtime_offset, 9, @intCast(next_addr));
    try writeImm32(image, runtime_offset, 17, values.rela_count);
    try patchRip32(image, image_base, runtime_offset, 28, values.rela_address);
    const tls_immediate = std.math.add(u64, runtime_offset, 58) catch return error.InvalidRelocation;
    if (tls_immediate > image.len or image.len - tls_immediate < 8) return error.InvalidRelocation;
    std.mem.writeInt(u64, image[@intCast(tls_immediate)..][0..8], values.tp, .little);
    try patchRip32(image, image_base, runtime_offset, 98, values.init_start);
    try patchRip32(image, image_base, runtime_offset, 105, values.init_end);
    try patchRip32(image, image_base, runtime_offset, 133, values.main);
    try patchRip32(image, image_base, runtime_offset, 145, values.fini_end);
    try patchRip32(image, image_base, runtime_offset, 152, values.fini_start);
}

fn writeImm32(image: []u8, runtime_offset: u64, field_offset: u64, value: u32) !void {
    const offset = std.math.add(u64, runtime_offset, field_offset) catch return error.InvalidRelocation;
    if (offset > image.len or image.len - offset < 4) return error.InvalidRelocation;
    std.mem.writeInt(u32, image[@intCast(offset)..][0..4], value, .little);
}

fn patchRip32(
    image: []u8,
    image_base: u64,
    runtime_offset: u64,
    field_offset: u64,
    target: u64,
) !void {
    const runtime_addr = std.math.add(u64, image_base, runtime_offset) catch return error.InvalidRelocation;
    const field_addr = std.math.add(u64, runtime_addr, field_offset) catch return error.InvalidRelocation;
    const value = @as(i128, target) - @as(i128, field_addr) - 4;
    if (value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.InvalidRelocation;
    const offset = std.math.add(u64, runtime_offset, field_offset) catch return error.InvalidRelocation;
    if (offset > image.len or image.len - offset < 4) return error.InvalidRelocation;
    std.mem.writeInt(u32, image[@intCast(offset)..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
}
