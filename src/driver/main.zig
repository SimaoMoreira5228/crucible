const std = @import("std");
const crucible = @import("crucible");
const Arguments = @import("arguments.zig").Arguments;
const toolchain = @import("toolchain.zig");
const dependencies = @import("dependencies.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const all = try init.minimal.args.toSlice(arena);
    const words = try arena.alloc([]const u8, all.len);
    for (all, words) |from, *to| to.* = from;

    const parsed = try Arguments.parse(arena, words[1..]);
    const arguments = switch (parsed) {
        .parsed => |arguments| arguments,
        .failed => |failure| {
            const reason: []const u8 = switch (failure.reason) {
                .missing_value => "requires a value",
                .invalid_value => "has an invalid value",
                .unsupported => "is not supported",
            };
            std.debug.print("crucible: option '{s}' {s}\n", .{ failure.option, reason });
            std.process.exit(1);
        },
    };
    if (arguments.version) {
        // NOTE: configure scripts read this from the standard output.
        try std.Io.File.stdout().writeStreamingAll(init.io, "crucible, a C compiler on INGOT\n");
        if (arguments.inputs.items.len == 0) return;
    }
    if (arguments.inputs.items.len == 0 and arguments.linker.items.len == 0) {
        std.debug.print("usage: crucible [options] file.c... [-o output]\n", .{});
        std.process.exit(1);
    }
    if (arguments.compile_only and arguments.output != null and arguments.inputs.items.len > 1) {
        std.debug.print("crucible: -o names one file, but there are several to compile\n", .{});
        std.process.exit(1);
    }

    const system = try toolchain.Toolchain.detect(arena, init.io);
    const options = crucible.Options{
        .quote_directories = arguments.quote_directories.items,
        .directories = try std.mem.concat(arena, []const u8, &.{
            arguments.include_directories.items,
            arguments.system_directories.items,
            system.directories,
        }),
        .predefines = try std.mem.concat(arena, u8, &.{ system.predefines, arguments.definitions.items }),
    };

    if (arguments.preprocess_only or arguments.dependencies == .instead) {
        for (arguments.inputs.items) |path| {
            if (!try preprocessOne(init.gpa, init.io, path, options, system, arguments)) std.process.exit(1);
        }
        return;
    }

    // TODO: compile the inputs on all cores.
    var objects: std.ArrayList([]const u8) = .empty;
    var temporaries: std.ArrayList([]const u8) = .empty;
    var failed = false;
    for (arguments.inputs.items) |path| {
        const object = try objectPath(arena, path, arguments);
        if (!try compileOne(init.gpa, arena, init.io, path, object, options, system, arguments)) {
            failed = true;
            continue;
        }
        try objects.append(arena, object);
        if (!arguments.compile_only) try temporaries.append(arena, object);
    }

    if (!failed and !arguments.compile_only) {
        try objects.appendSlice(arena, arguments.linker.items);
        failed = !try toolchain.link(arena, init.io, objects.items, arguments.output orelse "a.out", &.{});
    }
    for (temporaries.items) |path| {
        std.Io.Dir.cwd().deleteFile(init.io, path) catch {};
    }
    if (failed) std.process.exit(1);
}

fn objectPath(arena: std.mem.Allocator, input: []const u8, arguments: Arguments) ![]const u8 {
    const stem = std.fs.path.stem(input);
    const extension = if (arguments.emit_ir) "ig" else "o";
    if (arguments.compile_only) return arguments.output orelse try std.fmt.allocPrint(arena, "{s}.{s}", .{ stem, extension });
    const output = arguments.output orelse "a.out";
    return std.fmt.allocPrint(arena, "{s}.{s}.tmp.o", .{ output, stem });
}

// NOTE: null once a diagnostic has been reported.
fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    options: crucible.Options,
    settings: crucible.Settings,
) !?[]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    const result = try crucible.compile(gpa, arena, io, path, source, options, settings);
    if (settings.warnings) |warnings| {
        for (warnings.items) |warning| printWarning(warning, path);
    }
    switch (result) {
        .object => |bytes| return bytes,
        .failed => |diagnostic| {
            const file = if (diagnostic.path.len > 0) diagnostic.path else path;
            std.debug.print("{s}:{d}: error: {s}\n", .{ file, diagnostic.line, diagnostic.message });
            return null;
        },
    }
}

fn printWarning(diagnostic: anytype, fallback_path: []const u8) void {
    const path = if (diagnostic.path.len > 0) diagnostic.path else fallback_path;
    std.debug.print("{s}:{d}: warning: {s}\n", .{ path, diagnostic.line, diagnostic.message });
}

fn rule(
    arena: std.mem.Allocator,
    path: []const u8,
    target: []const u8,
    includes: []const []const u8,
    system: toolchain.Toolchain,
    arguments: Arguments,
) ![]const u8 {
    const found = dependencies.Rule{
        .target = arguments.dependency_target orelse target,
        .source = path,
        .headers = includes,
        .excluded = if (arguments.system_dependencies) &.{} else system.directories,
        .phony = arguments.phony_dependencies,
    };
    return found.render(arena);
}

fn emitText(io: std.Io, output: ?[]const u8, text: []const u8) !void {
    if (output) |file| return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

fn preprocessOne(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    options: crucible.Options,
    system: toolchain.Toolchain,
    arguments: Arguments,
) !bool {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const arena = unit.allocator();
    var includes: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const settings = crucible.Settings{ .emit = .preprocessed, .includes = &includes, .warnings = &warnings };
    const text = try run(gpa, arena, io, path, options, settings) orelse return false;
    if (arguments.dependencies != .instead) {
        try emitText(io, arguments.output, text);
        return true;
    }
    const target = try std.fmt.allocPrint(arena, "{s}.o", .{std.fs.path.stem(path)});
    const found = try rule(arena, path, target, includes.items, system, arguments);
    try emitText(io, arguments.dependency_file orelse arguments.output, found);
    return true;
}

fn compileOne(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    object: []const u8,
    options: crucible.Options,
    system: toolchain.Toolchain,
    arguments: Arguments,
) !bool {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const memory = unit.allocator();
    var includes: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const settings = crucible.Settings{
        .optimization = arguments.optimization,
        .emit = if (arguments.emit_ir) .ir else .object,
        .pic = arguments.pic,
        .debug = arguments.debug,
        .includes = &includes,
        .warnings = &warnings,
    };
    const bytes = try run(gpa, memory, io, path, options, settings) orelse return false;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = object, .data = bytes });
    if (arguments.dependencies != .beside) return true;

    // NOTE: the rule names what the build asked for, which is the program when compiling and linking at once.
    const target = if (arguments.compile_only) object else arguments.output orelse "a.out";
    const file = arguments.dependency_file orelse blk: {
        const stem = if (arguments.output) |output| output[0 .. output.len - std.fs.path.extension(output).len] else std.fs.path.stem(path);
        break :blk try std.fmt.allocPrint(arena, "{s}.d", .{stem});
    };
    try emitText(io, file, try rule(memory, path, target, includes.items, system, arguments));
    return true;
}
