const std = @import("std");

pub const Error = error{SourceTooLarge} || std.mem.Allocator.Error;

// NOTE: a file after translation phase 2, with every backslash-newline removed.
pub const Source = struct {
    text: []const u8,
    // NOTE: where in `text` each removal happened, ascending.
    splices: []const Splice,
    owned: ?[]u8,

    pub const Splice = struct {
        offset: u32,
        removed: u32,
    };

    // NOTE: `bytes` must outlive the result, which borrows it when there is nothing to splice.
    pub fn init(gpa: std.mem.Allocator, bytes: []const u8) Error!Source {
        if (bytes.len > std.math.maxInt(u32)) return error.SourceTooLarge;

        var next = findSplice(bytes, 0);
        if (next == null) return .{ .text = bytes, .splices = &.{}, .owned = null };

        const text = try gpa.alloc(u8, bytes.len);
        errdefer gpa.free(text);
        var splices: std.ArrayList(Splice) = .empty;
        errdefer splices.deinit(gpa);

        var read: usize = 0;
        var written: usize = 0;
        var removed: u32 = 0;
        while (next) |splice| {
            const kept = bytes[read..splice.start];
            @memcpy(text[written..][0..kept.len], kept);
            written += kept.len;
            removed += @intCast(splice.end - splice.start);
            try splices.append(gpa, .{ .offset = @intCast(written), .removed = removed });
            read = splice.end;
            next = findSplice(bytes, read);
        }
        const rest = bytes[read..];
        @memcpy(text[written..][0..rest.len], rest);
        written += rest.len;

        return .{
            .text = text[0..written],
            .splices = try splices.toOwnedSlice(gpa),
            .owned = text,
        };
    }

    pub fn deinit(self: *Source, gpa: std.mem.Allocator) void {
        if (self.owned) |owned| gpa.free(owned);
        gpa.free(self.splices);
        self.* = undefined;
    }

    pub fn fileOffset(self: Source, offset: u32) u32 {
        const after = std.sort.upperBound(Splice, self.splices, offset, compareOffset);
        if (after == 0) return offset;
        return offset + self.splices[after - 1].removed;
    }

    fn compareOffset(offset: u32, splice: Splice) std.math.Order {
        return std.math.order(offset, splice.offset);
    }
};

const Range = struct {
    start: usize,
    end: usize,
};

fn findSplice(bytes: []const u8, from: usize) ?Range {
    var at = from;
    while (std.mem.findScalarPos(u8, bytes, at, '\\')) |start| {
        const rest = bytes[start + 1 ..];
        if (std.mem.startsWith(u8, rest, "\n")) return .{ .start = start, .end = start + 2 };
        if (std.mem.startsWith(u8, rest, "\r\n")) return .{ .start = start, .end = start + 3 };
        at = start + 1;
    }
    return null;
}
