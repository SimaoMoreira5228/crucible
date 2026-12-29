const std = @import("std");
const crucible = @import("crucible");
const Arguments = @import("arguments.zig").Arguments;

// NOTE: the system C compiler, asked for what its headers expect and used to link.
pub const Toolchain = struct {
    directories: []const []const u8,
    predefines: []const u8,

    pub fn detect(arena: std.mem.Allocator, io: std.Io, verbose: bool, standard: ?[]const u8) !Toolchain {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ "cc", "-E", "-dM", "-Wp,-v", "-xc", "/dev/null" });
        if (standard) |flag| try argv.append(arena, flag);

        if (verbose) try printCommand(arena, "probing compiler", argv.items);
        const probe = try std.process.run(arena, io, .{ .argv = argv.items });
        if (!probe.term.success()) return error.ToolchainFailed;

        var directories: std.ArrayList([]const u8) = .empty;
        if (try ownHeaders(arena, io)) |path| try directories.append(arena, path);
        var lines = std.mem.splitScalar(u8, probe.stderr, '\n');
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
        return .{ .directories = directories.items, .predefines = probe.stdout };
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

// NOTE: added to the baseline macros of the system compiler. Only what Crucible generates is claimed.
pub const avx2_predefines =
    \\#define __AVX__ 1
    \\#define __AVX2__ 1
    \\#undef __BIGGEST_ALIGNMENT__
    \\#define __BIGGEST_ALIGNMENT__ 32
    \\
;

pub fn ssePredefines(level: crucible.SseLevel) []const u8 {
    return switch (level) {
        .baseline => "",
        .ssse3 => "#define __SSE3__ 1\n#define __SSSE3__ 1\n",
        .sse41 => "#define __SSE3__ 1\n#define __SSSE3__ 1\n#define __SSE4_1__ 1\n",
    };
}

// NOTE: AVX2 includes SSE4.1, and otherwise an option outranks what `-march` implies.
pub fn selectsSse(arena: std.mem.Allocator, io: std.Io, arguments: Arguments, avx2: bool) !crucible.SseLevel {
    if (avx2) return .sse41;
    if (arguments.sse) |level| return level;
    const flag = arguments.march orelse return .baseline;
    const probe = try std.process.run(arena, io, .{ .argv = &.{ "cc", "-E", "-dM", "-xc", "/dev/null", flag } });
    if (!probe.term.success()) return error.UnknownArchitecture;
    if (std.mem.indexOf(u8, probe.stdout, "#define __SSE4_1__ ") != null) return .sse41;
    if (std.mem.indexOf(u8, probe.stdout, "#define __SSSE3__ ") != null) return .ssse3;
    return .baseline;
}

// NOTE: the probe runs unoptimized, and headers drop `always_inline` when they see `__NO_INLINE__`.
// TODO: define `__OPTIMIZE__` once builtins take arguments that are only constant after inlining;
// the system intrinsic headers pass parameters to them under it.
pub fn optimizationPredefines(level: u8) []const u8 {
    return if (level == 0) "" else "#undef __NO_INLINE__\n";
}

pub fn selectsAvx2(arena: std.mem.Allocator, io: std.Io, arguments: Arguments) !bool {
    var enabled = arguments.avx2 orelse false;
    if (arguments.avx2 == null) {
        if (arguments.march) |flag| {
            const probe = try std.process.run(arena, io, .{
                .argv = &.{ "cc", "-E", "-dM", "-xc", "/dev/null", flag },
            });
            if (!probe.term.success()) return error.UnknownArchitecture;
            enabled = std.mem.indexOf(u8, probe.stdout, "#define __AVX2__ ") != null;
        }
    }
    if (arguments.avx and !enabled) return error.AvxWithoutAvx2;
    return enabled;
}

pub fn featureError(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnknownArchitecture => "the system compiler does not know the -march value",
        error.AvxWithoutAvx2 => "-mavx without AVX2 is not supported; use -mavx2, or drop the option",
        else => null,
    };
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
