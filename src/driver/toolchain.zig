const std = @import("std");

// NOTE: the system C compiler, asked for what its headers expect and used to link.
pub const Toolchain = struct {
    directories: []const []const u8,
    predefines: []const u8,

    pub fn detect(arena: std.mem.Allocator, io: std.Io) !Toolchain {
        const macros = try std.process.run(arena, io, .{ .argv = &.{ "cc", "-E", "-dM", "-xc", "/dev/null" } });
        if (!macros.term.success()) return error.ToolchainFailed;
        const search = try std.process.run(arena, io, .{ .argv = &.{ "cc", "-E", "-Wp,-v", "-xc", "/dev/null" } });
        if (!search.term.success()) return error.ToolchainFailed;

        var directories: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, search.stderr, '\n');
        var listing = false;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "#include <...>")) {
                listing = true;
            } else if (std.mem.startsWith(u8, line, "End of search list")) {
                break;
            } else if (listing) {
                try directories.append(arena, std.mem.trim(u8, line, " "));
            }
        }
        return .{ .directories = directories.items, .predefines = macros.stdout };
    }
};

pub fn link(arena: std.mem.Allocator, io: std.Io, objects: []const []const u8, output: []const u8, extra: []const []const u8) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "cc");
    try argv.appendSlice(arena, objects);
    try argv.appendSlice(arena, &.{ "-o", output });
    try argv.appendSlice(arena, extra);

    var child = try std.process.spawn(io, .{ .argv = argv.items });
    const term = try child.wait(io);
    return term.success();
}
