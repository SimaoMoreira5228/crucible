const std = @import("std");

// NOTE: the system C compiler, asked for what its headers expect and used to link.
pub const Toolchain = struct {
    directories: []const []const u8,
    predefines: []const u8,

    pub fn detect(arena: std.mem.Allocator, io: std.Io, verbose: bool, standard: ?[]const u8) !Toolchain {
        var macro_argv: std.ArrayList([]const u8) = .empty;
        try macro_argv.appendSlice(arena, &.{ "cc", "-E", "-dM", "-xc", "/dev/null" });
        if (standard) |flag| try macro_argv.append(arena, flag);
        if (verbose) try printCommand(arena, "probing compiler macros", macro_argv.items);
        const macros = try std.process.run(arena, io, .{ .argv = macro_argv.items });
        if (!macros.term.success()) return error.ToolchainFailed;
        const search_argv = &.{ "cc", "-E", "-Wp,-v", "-xc", "/dev/null" };
        if (verbose) try printCommand(arena, "probing include paths", search_argv);
        const search = try std.process.run(arena, io, .{ .argv = search_argv });
        if (!search.term.success()) return error.ToolchainFailed;

        var directories: std.ArrayList([]const u8) = .empty;
        if (try ownHeaders(arena, io)) |path| try directories.append(arena, path);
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

fn ownHeaders(arena: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const binary = std.process.executableDirPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const path = try std.fs.path.resolve(arena, &.{ binary, "..", "lib", "crucible", "include" });
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return path;
}

pub fn machine(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const found = try std.process.run(arena, io, .{ .argv = &.{ "cc", "-dumpmachine" } });
    if (!found.term.success()) return error.ToolchainFailed;
    return found.stdout;
}

pub fn link(
    arena: std.mem.Allocator,
    io: std.Io,
    objects: []const []const u8,
    output: []const u8,
    extra: []const []const u8,
    verbose: bool,
) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "cc");
    try argv.appendSlice(arena, objects);
    try argv.appendSlice(arena, &.{ "-o", output });
    try argv.appendSlice(arena, extra);
    return spawnLinker(arena, io, argv.items, verbose);
}

pub fn linkExplicit(
    arena: std.mem.Allocator,
    io: std.Io,
    flags: []const []const u8,
    inputs: []const []const u8,
    output: []const u8,
    verbose: bool,
) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "cc");
    try argv.appendSlice(arena, flags);
    try argv.appendSlice(arena, inputs);
    try argv.appendSlice(arena, &.{ "-o", output });
    return spawnLinker(arena, io, argv.items, verbose);
}

fn spawnLinker(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    verbose: bool,
) !bool {
    if (verbose) try printCommand(arena, "linking", argv);
    var child = try std.process.spawn(io, .{ .argv = argv });
    const term = try child.wait(io);
    return term.success();
}

fn printCommand(arena: std.mem.Allocator, action: []const u8, argv: []const []const u8) !void {
    const encoded = try std.json.Stringify.valueAlloc(arena, argv, .{});
    std.debug.print("crucible: {s} argv={s}\n", .{ action, encoded });
}
