const std = @import("std");
const toolchain = @import("toolchain.zig");
const image = @import("sdk_image");

const Options = struct {
    sysroot: []const u8,
    target: []const u8,
    output: []const u8,
    verbose: bool = false,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !bool {
    const options = parseArguments(io, args) catch |err| {
        reportArgumentError(err);
        return false;
    };
    const parsed = options orelse return true;
    const system = toolchain.Toolchain.detect(arena, io, parsed.verbose, null) catch |err| {
        std.debug.print("crucible: sdk: cannot detect the system compiler: {s}\n", .{@errorName(err)});
        return false;
    };
    return image.generate(gpa, io, arena, .{
        .sysroot = parsed.sysroot,
        .target = parsed.target,
        .output = parsed.output,
        .predefines = system.predefines,
        .verbose = parsed.verbose,
    });
}

fn parseArguments(io: std.Io, args: []const []const u8) !?Options {
    if (args.len == 0) return error.MissingCommand;
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        printHelp(io);
        return null;
    }
    if (!std.mem.eql(u8, args[0], "build")) return error.UnknownCommand;
    var sysroot: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var verbose = false;
    var index: usize = 1;
    while (index < args.len) {
        const argument = args[index];
        index += 1;
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            printHelp(io);
            return null;
        }
        if (std.mem.eql(u8, argument, "-v") or std.mem.eql(u8, argument, "--verbose")) {
            verbose = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--sysroot")) {
            if (index >= args.len) return error.MissingValue;
            sysroot = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--sysroot=")) {
            sysroot = argument["--sysroot=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "--target")) {
            if (index >= args.len) return error.MissingValue;
            target = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--target=")) {
            target = argument["--target=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "--output")) {
            if (index >= args.len) return error.MissingValue;
            output = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--output=")) {
            output = argument["--output=".len..];
            continue;
        }
        if (argument.len > 0 and argument[0] == '-') return error.UnsupportedOption;
        return error.UnexpectedArgument;
    }
    return .{
        .sysroot = sysroot orelse return error.MissingSysroot,
        .target = target orelse return error.MissingTarget,
        .output = output orelse return error.MissingOutput,
        .verbose = verbose,
    };
}

fn reportArgumentError(err: anyerror) void {
    const message: []const u8 = switch (err) {
        error.MissingCommand, error.UnknownCommand => "usage: crucible sdk build --sysroot DIR --target ARCH --output IMAGE",
        error.MissingSysroot => "missing --sysroot DIR",
        error.MissingTarget => "missing --target ARCH",
        error.MissingOutput => "missing --output IMAGE",
        error.MissingValue => "option requires a value",
        error.UnsupportedOption => "unsupported option",
        error.UnexpectedArgument => "unexpected positional argument",
        else => @errorName(err),
    };
    std.debug.print("crucible: sdk: {s}\n", .{message});
}

fn printHelp(io: std.Io) void {
    std.Io.File.stdout().writeStreamingAll(
        io,
        "usage: crucible sdk build --sysroot DIR --target ARCH --output IMAGE [options]\n" ++
            "  -v, --verbose      show image generation details\n",
    ) catch {};
}
