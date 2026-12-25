const std = @import("std");

// NOTE: the rule `-M` asks for, which tells `make` what an object was compiled from.
pub const Rule = struct {
    target: []const u8,
    source: []const u8,
    headers: []const []const u8,
    // NOTE: headers under these are left out.
    excluded: []const []const u8 = &.{},
    // NOTE: a rule for each header as well, so that deleting one does not stop the build.
    phony: bool = false,

    fn listed(self: Rule, header: []const u8) bool {
        for (self.excluded) |directory| {
            if (std.mem.startsWith(u8, header, directory)) return false;
        }
        return !std.mem.eql(u8, header, self.source);
    }

    pub fn render(self: Rule, arena: std.mem.Allocator) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try text.print(arena, "{s}: {s}", .{ self.target, self.source });
        for (self.headers) |header| {
            if (self.listed(header)) try text.print(arena, " \\\n {s}", .{header});
        }
        try text.append(arena, '\n');
        if (!self.phony) return text.items;
        for (self.headers) |header| {
            if (self.listed(header)) try text.print(arena, "{s}:\n", .{header});
        }
        return text.items;
    }
};
