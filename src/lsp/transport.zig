const std = @import("std");
const cancel_mod = @import("../cancel.zig");

pub const Limits = struct {
    max_header_bytes: usize = 4096,
    max_content_bytes: usize = 8 * 1024 * 1024,
};

pub const FrameError = error{
    HeaderTooLarge,
    MessageTooLarge,
    InvalidHeader,
    UnexpectedEof,
};

pub const Reader = struct {
    io: std.Io,
    file: std.Io.File,
    limits: Limits,
    buffer: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub fn init(io: std.Io, file: std.Io.File, limits: Limits) Reader {
        return .{ .io = io, .file = file, .limits = limits };
    }

    pub fn read(self: *Reader, arena: std.mem.Allocator, cancel: ?cancel_mod.Cancellation) !?[]const u8 {
        if (cancel) |token| try token.check();
        var header: std.ArrayList(u8) = .empty;
        while (true) {
            const byte = try self.nextByte();
            if (byte == null) {
                if (header.items.len == 0) return null;
                return error.UnexpectedEof;
            }
            try header.append(arena, byte.?);
            if (header.items.len > self.limits.max_header_bytes) return error.HeaderTooLarge;
            if (header.items.len >= 4 and
                std.mem.eql(u8, header.items[header.items.len - 4 ..], "\r\n\r\n"))
            {
                break;
            }
        }
        const content_length = parseHeader(header.items[0 .. header.items.len - 4]) orelse
            return error.InvalidHeader;
        if (content_length > self.limits.max_content_bytes) return error.MessageTooLarge;
        return try self.readExact(arena, content_length, cancel);
    }

    fn nextByte(self: *Reader) !?u8 {
        if (!try self.fill()) return null;
        const byte = self.buffer[self.start];
        self.start += 1;
        return byte;
    }

    fn fill(self: *Reader) !bool {
        if (self.start < self.end) return true;
        var buffers: [1][]u8 = .{self.buffer[0..]};
        const read_count = self.file.readStreaming(self.io, buffers[0..]) catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return err,
        };
        if (read_count == 0) return false;
        self.start = 0;
        self.end = read_count;
        return true;
    }

    fn readExact(
        self: *Reader,
        arena: std.mem.Allocator,
        length: usize,
        cancel: ?cancel_mod.Cancellation,
    ) ![]const u8 {
        if (length == 0) return "";
        const result = try arena.alloc(u8, length);
        var written: usize = 0;
        while (written < length) {
            if (cancel) |token| try token.check();
            if (!try self.fill()) return error.UnexpectedEof;
            const available = @min(self.end - self.start, length - written);
            @memcpy(result[written..][0..available], self.buffer[self.start..][0..available]);
            self.start += available;
            written += available;
        }
        return result;
    }
};

pub fn readFromReader(
    arena: std.mem.Allocator,
    reader: *std.Io.Reader,
    limits: Limits,
    cancel: ?cancel_mod.Cancellation,
) !?[]const u8 {
    if (cancel) |token| try token.check();
    var header: std.ArrayList(u8) = .empty;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (header.items.len == 0) return null;
                return error.UnexpectedEof;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (cancel) |token| try token.check();
        try header.append(arena, byte);
        if (header.items.len > limits.max_header_bytes) return error.HeaderTooLarge;
        if (header.items.len >= 4 and
            std.mem.eql(u8, header.items[header.items.len - 4 ..], "\r\n\r\n"))
        {
            break;
        }
    }
    const content_length = parseHeader(header.items[0 .. header.items.len - 4]) orelse
        return error.InvalidHeader;
    if (content_length > limits.max_content_bytes) return error.MessageTooLarge;
    if (content_length == 0) return "";
    const result = try arena.alloc(u8, content_length);
    var written: usize = 0;
    while (written < content_length) {
        if (cancel) |token| try token.check();
        const got = try reader.readSliceShort(result[written..]);
        if (got == 0) return error.UnexpectedEof;
        written += got;
    }
    return result;
}

pub fn writeToWriter(
    writer: *std.Io.Writer,
    payload: []const u8,
    limits: Limits,
) !void {
    if (payload.len > limits.max_content_bytes) return error.MessageTooLarge;
    var header_buffer: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "Content-Length: {d}\r\n\r\n", .{payload.len});
    try writer.writeAll(header);
    try writer.writeAll(payload);
    try writer.flush();
}

pub fn appendFrame(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    payload: []const u8,
    limits: Limits,
) !void {
    if (payload.len > limits.max_content_bytes) return error.MessageTooLarge;
    try output.print(arena, "Content-Length: {d}\r\n\r\n", .{payload.len});
    try output.appendSlice(arena, payload);
}

pub fn encodeFrame(
    arena: std.mem.Allocator,
    payload: []const u8,
    limits: Limits,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try appendFrame(arena, &output, payload, limits);
    return output.items;
}

pub fn writeFrame(
    io: std.Io,
    file: std.Io.File,
    payload: []const u8,
    limits: Limits,
) !void {
    if (payload.len > limits.max_content_bytes) return error.MessageTooLarge;
    var header_buffer: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "Content-Length: {d}\r\n\r\n", .{payload.len});
    try file.writeStreamingAll(io, header);
    try file.writeStreamingAll(io, payload);
}

fn parseHeader(header: []const u8) ?usize {
    var content_length: ?usize = null;
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) return null;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Content-Length")) continue;
        if (content_length != null) return null;
        content_length = std.fmt.parseInt(usize, value, 10) catch return null;
    }
    return content_length;
}
