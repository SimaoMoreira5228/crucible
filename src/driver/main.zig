const std = @import("std");
const crucible = @import("crucible");
const Arguments = @import("arguments.zig").Arguments;
const toolchain = @import("toolchain.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const all = try init.minimal.args.toSlice(arena);
    const words = try arena.alloc([]const u8, all.len);
    for (all, words) |from, *to| to.* = from;

    const arguments = try Arguments.parse(arena, words[1..]);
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
        .directories = try std.mem.concat(arena, []const u8, &.{ arguments.include_directories.items, system.directories }),
        .predefines = try std.mem.concat(arena, u8, &.{ system.predefines, arguments.definitions.items }),
    };

    // TODO: compile the inputs on all cores.
    var objects: std.ArrayList([]const u8) = .empty;
    var temporaries: std.ArrayList([]const u8) = .empty;
    var failed = false;
    for (arguments.inputs.items) |path| {
        const object = try objectPath(arena, path, arguments);
        if (!try compileOne(init.gpa, arena, init.io, path, object, options, arguments)) {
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

fn compileOne(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    object: []const u8,
    options: crucible.Options,
    arguments: Arguments,
) !bool {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, unit.allocator(), .unlimited);
    const emit: crucible.Emit = if (arguments.emit_ir) .ir else .object;
    switch (try crucible.compile(gpa, unit.allocator(), io, path, source, options, arguments.optimization, emit)) {
        .object => |bytes| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = object, .data = bytes });
            return true;
        },
        .failed => |diagnostic| {
            const text = try std.fmt.allocPrint(arena, "{s}:{d}: error: {s}\n", .{ if (diagnostic.path.len > 0) diagnostic.path else path, diagnostic.line, diagnostic.message });
            std.debug.print("{s}", .{text});
            return false;
        },
    }
}
