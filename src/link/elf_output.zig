const std = @import("std");

pub const Section = struct {
    name: []const u8,
    section_type: u32,
    flags: u64,
    addr: u64,
    offset: u64,
    size: u64,
    alignment: u64 = 1,
    entsize: u64 = 0,
};

const elf_header_size: usize = 64;
const program_header_size: usize = 56;
const section_header_size: usize = 64;

pub const Tls = struct {
    offset: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64,
};

pub fn layoutSize(sections: []const Section, sections_offset: usize) usize {
    return sections_offset + (sections.len + 1) * section_header_size;
}

pub fn write(
    image: []u8,
    base: u64,
    image_type: u16,
    entry: u64,
    first_filesz: u64,
    data_offset: u64,
    data_filesz: u64,
    data_memsz: u64,
    tls: ?Tls,
    sections: []const Section,
    shstrtab_index: usize,
    shstrtab_offset: usize,
    headers_offset: usize,
) void {
    const ident = [_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    @memcpy(image[0..16], &ident);
    std.mem.writeInt(u16, image[16..18], image_type, .little);
    std.mem.writeInt(u16, image[18..20], 62, .little);
    std.mem.writeInt(u32, image[20..24], 1, .little);
    std.mem.writeInt(u64, image[24..32], entry, .little);
    std.mem.writeInt(u64, image[32..40], 64, .little);
    std.mem.writeInt(u64, image[40..48], headers_offset, .little);
    std.mem.writeInt(u32, image[48..52], 0, .little);
    std.mem.writeInt(u16, image[52..54], elf_header_size, .little);
    std.mem.writeInt(u16, image[54..56], program_header_size, .little);
    const program_header_count: u16 = if (tls != null) 4 else 3;
    std.mem.writeInt(u16, image[56..58], program_header_count, .little);
    std.mem.writeInt(u16, image[58..60], section_header_size, .little);
    std.mem.writeInt(u16, image[60..62], @intCast(sections.len + 1), .little);
    std.mem.writeInt(u16, image[62..64], @intCast(shstrtab_index + 1), .little);

    writeProgramHeader(image, 64, 1, 5, 0, base, first_filesz, first_filesz, 0x1000);
    writeProgramHeader(
        image,
        64 + program_header_size,
        1,
        6,
        data_offset,
        base + data_offset,
        data_filesz,
        data_memsz,
        0x1000,
    );
    writeProgramHeader(image, 64 + program_header_size * 2, 0x6474e551, 6, 0, 0, 0, 0, 16);
    if (tls) |segment| {
        writeProgramHeader(
            image,
            64 + program_header_size * 3,
            7,
            4,
            segment.offset,
            base + segment.offset,
            segment.filesz,
            segment.memsz,
            segment.alignment,
        );
    }

    var name_offset: u64 = 1;
    for (sections, 0..) |section, index| {
        const offset = headers_offset + (index + 1) * section_header_size;
        std.mem.writeInt(u32, image[offset..][0..4], @intCast(name_offset), .little);
        std.mem.writeInt(u32, image[offset + 4 ..][0..4], section.section_type, .little);
        std.mem.writeInt(u64, image[offset + 8 ..][0..8], section.flags, .little);
        std.mem.writeInt(u64, image[offset + 16 ..][0..8], section.addr, .little);
        std.mem.writeInt(u64, image[offset + 24 ..][0..8], section.offset, .little);
        std.mem.writeInt(u64, image[offset + 32 ..][0..8], section.size, .little);
        std.mem.writeInt(u32, image[offset + 40 ..][0..4], 0, .little);
        std.mem.writeInt(u32, image[offset + 44 ..][0..4], 0, .little);
        std.mem.writeInt(u64, image[offset + 48 ..][0..8], section.alignment, .little);
        std.mem.writeInt(u64, image[offset + 56 ..][0..8], section.entsize, .little);
        name_offset += section.name.len + 1;
    }

    var text_offset = shstrtab_offset;
    image[text_offset] = 0;
    text_offset += 1;
    for (sections) |section| {
        @memcpy(image[text_offset..][0..section.name.len], section.name);
        image[text_offset + section.name.len] = 0;
        text_offset += section.name.len + 1;
    }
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
