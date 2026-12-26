const std = @import("std");

pub const code = [_]u8{
    0x48, 0xbe, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x48, 0x85, 0xf6, 0x74, 0x0f, 0x48,
    0x89, 0x36, 0xbf, 0x02, 0x10, 0x00, 0x00, 0xb8,
    0x9e, 0x00, 0x00, 0x00, 0x0f, 0x05, 0x31, 0xed,
    0x48, 0x83, 0xe4, 0xf0, 0x48, 0x8d, 0x1d, 0x00,
    0x00, 0x00, 0x00, 0x48, 0x8d, 0x2d, 0x00, 0x00,
    0x00, 0x00, 0x48, 0x39, 0xeb, 0x73, 0x10, 0x48,
    0x8b, 0x03, 0x48, 0x85, 0xc0, 0x74, 0x02, 0xff,
    0xd0, 0x48, 0x83, 0xc3, 0x08, 0xeb, 0xeb, 0x48,
    0x8d, 0x05, 0x00, 0x00, 0x00, 0x00, 0xff, 0xd0,
    0x41, 0x89, 0xc4, 0x48, 0x8d, 0x1d, 0x00, 0x00,
    0x00, 0x00, 0x48, 0x8d, 0x2d, 0x00, 0x00, 0x00,
    0x00, 0x48, 0x39, 0xeb, 0x76, 0x10, 0x48, 0x83,
    0xeb, 0x08, 0x48, 0x8b, 0x03, 0x48, 0x85, 0xc0,
    0x74, 0xef, 0xff, 0xd0, 0xeb, 0xeb, 0x44, 0x89,
    0xe7, 0xb8, 0xe7, 0x00, 0x00, 0x00, 0x0f, 0x05,
    0xf4,
};

pub const Patch = struct {
    tp: u64,
    init_start: u64,
    init_end: u64,
    main: u64,
    fini_end: u64,
    fini_start: u64,
};

pub fn patch(image: []u8, image_base: u64, runtime_offset: u64, values: Patch) !void {
    const tls_immediate = std.math.add(u64, runtime_offset, 2) catch return error.InvalidRelocation;
    if (tls_immediate + 8 > image.len) return error.InvalidRelocation;
    std.mem.writeInt(u64, image[@intCast(tls_immediate)..][0..8], values.tp, .little);
    try patchRip32(image, image_base, runtime_offset, 39, values.init_start);
    try patchRip32(image, image_base, runtime_offset, 46, values.init_end);
    try patchRip32(image, image_base, runtime_offset, 74, values.main);
    try patchRip32(image, image_base, runtime_offset, 86, values.fini_end);
    try patchRip32(image, image_base, runtime_offset, 93, values.fini_start);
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
    const offset_u64 = std.math.add(u64, runtime_offset, field_offset) catch return error.InvalidRelocation;
    const offset: usize = @intCast(offset_u64);
    if (offset > image.len or image.len - offset < 4) return error.InvalidRelocation;
    std.mem.writeInt(u32, image[offset..][0..4], @bitCast(@as(i32, @intCast(value))), .little);
}
