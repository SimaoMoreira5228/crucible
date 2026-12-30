const std = @import("std");
const crucible = @import("crucible");
const toolchain = @import("toolchain.zig");

pub const TaskSpec = struct {
    source: []const u8,
    object: []const u8,
    options: crucible.Options,
    settings: crucible.Settings,
    dependencies_mode: @import("arguments.zig").Dependencies = .none,
    system_dependencies: bool = true,
    excluded_directories: []const []const u8 = &.{},
    dependency_file: ?[]const u8 = null,
    dependency_target: ?[]const u8 = null,
    phony_dependencies: bool = false,
};

pub const LinkPlan = struct {
    output: []const u8,
    flags: []const []const u8,
    inputs: []const []const u8,
};

pub const Caches = struct {
    lexical: ?*crucible.LexicalCache,
    capsule: ?*crucible.CapsuleCache,
    semantic: ?*crucible.SemanticCache,
};

pub const ParsedProject = struct {
    specs: []TaskSpec,
    link: LinkPlan,
};

pub fn parse(
    arena: std.mem.Allocator,
    io: std.Io,
    commands_path: []const u8,
    link_path: []const u8,
    cwd: []const u8,
    system: *const toolchain.Toolchain,
    caches: Caches,
    verify_capsules: bool,
) !?ParsedProject {
    const link = try parseLinkPlan(arena, io, link_path, cwd) orelse return null;
    const commands_bytes = std.Io.Dir.cwd().readFileAlloc(io, commands_path, arena, .unlimited) catch |err| {
        report("cannot read {s}: {s}", .{ commands_path, @errorName(err) });
        return null;
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, commands_bytes, .{}) catch |err| {
        report("invalid compile_commands JSON in {s}: {s}", .{ commands_path, @errorName(err) });
        return null;
    };
    if (root != .array) {
        report("compile_commands must be a JSON array", .{});
        return null;
    }

    const tasks = try arena.alloc(TaskSpec, root.array.items.len);
    var outputs: std.StringHashMapUnmanaged(void) = .empty;
    for (root.array.items, tasks, 0..) |entry, *task, index| {
        const spec = try parseCommand(arena, io, index, entry, cwd, system, caches, verify_capsules) orelse return null;
        if (outputs.contains(spec.object)) {
            report("compile_commands entry {d} repeats output {s}", .{ index, spec.object });
            return null;
        }
        try outputs.put(arena, spec.object, {});
        task.* = spec;
    }
    return .{ .specs = tasks, .link = link };
}

fn parseCommand(
    arena: std.mem.Allocator,
    io: std.Io,
    index: usize,
    value: std.json.Value,
    cwd: []const u8,
    system: *const toolchain.Toolchain,
    caches: Caches,
    verify_capsules: bool,
) !?TaskSpec {
    if (value != .object) {
        report("compile_commands entry {d} must be an object", .{index});
        return null;
    }
    const object = value.object;
    const directory_text = jsonString(object, "directory") orelse {
        report("compile_commands entry {d} is missing directory", .{index});
        return null;
    };
    const file_text = jsonString(object, "file") orelse {
        report("compile_commands entry {d} is missing file", .{index});
        return null;
    };
    const directory = try resolvePath(arena, cwd, directory_text);
    const source = try resolvePath(arena, directory, file_text);

    var raw_arguments: std.ArrayList([]const u8) = .empty;
    if (object.get("arguments")) |arguments_value| {
        if (arguments_value != .array) {
            report("compile_commands entry {d} arguments must be an array", .{index});
            return null;
        }
        for (arguments_value.array.items) |item| {
            if (item != .string) {
                report("compile_commands entry {d} arguments must be strings", .{index});
                return null;
            }
            try raw_arguments.append(arena, item.string);
        }
    } else if (jsonString(object, "command")) |command| {
        splitCommand(arena, &raw_arguments, command) catch |err| {
            report("compile_commands entry {d} has invalid command string: {s}", .{ index, @errorName(err) });
            return null;
        };
    } else {
        report("compile_commands entry {d} needs arguments or command", .{index});
        return null;
    }
    if (raw_arguments.items.len < 2) {
        report("compile_commands entry {d} has no compiler arguments", .{index});
        return null;
    }

    const transformed = try rewriteArguments(arena, raw_arguments.items[1..], directory);
    const parsed = switch (try @import("arguments.zig").Arguments.parse(arena, transformed)) {
        .parsed => |arguments| arguments,
        .failed => |failure| {
            report("compile_commands entry {d} uses unsupported option '{s}'", .{ index, failure.option });
            return null;
        },
    };
    if (parsed.inputs.items.len != 1) {
        report("compile_commands entry {d} must name one source file", .{index});
        return null;
    }
    const resolved_input = try resolvePath(arena, directory, parsed.inputs.items[0]);
    if (!std.mem.eql(u8, resolved_input, source)) {
        report("compile_commands entry {d} source does not match its file field", .{index});
        return null;
    }
    if (!parsed.compile_only or parsed.emit_ir) {
        report("compile_commands entry {d} must compile to an object with -c", .{index});
        return null;
    }
    if (parsed.linker.items.len != 0 or parsed.dependencies == .instead) {
        report("compile_commands entry {d} contains link or dependency-generation-only options", .{index});
        return null;
    }

    const manifest_output = try optionalResolvedPath(arena, directory, jsonString(object, "output"));
    const argument_output = try optionalResolvedPath(arena, directory, parsed.output);
    const output = manifest_output orelse argument_output orelse blk: {
        const stem = std.fs.path.stem(source);
        const default_name = try std.fmt.allocPrint(arena, "{s}.o", .{stem});
        break :blk try resolvePath(arena, directory, default_name);
    };
    if (manifest_output != null and argument_output != null and
        !std.mem.eql(u8, manifest_output.?, argument_output.?))
    {
        report("compile_commands entry {d} output field disagrees with -o", .{index});
        return null;
    }

    const include_directories = try resolveDirectories(arena, directory, parsed.include_directories.items);
    const quote_directories = try resolveDirectories(arena, directory, parsed.quote_directories.items);
    const system_directories = try resolveDirectories(arena, directory, parsed.system_directories.items);
    const directories = try std.mem.concat(arena, []const u8, &.{
        include_directories,
        system_directories,
        system.directories,
    });
    const excluded_directories = try std.mem.concat(arena, []const u8, &.{
        system_directories,
        system.directories,
    });
    const avx2 = toolchain.selectsAvx2(arena, io, parsed) catch |err| {
        const message = toolchain.featureError(err) orelse return err;
        report("compile_commands entry {d}: {s}", .{ index, message });
        return null;
    };
    const sse = try toolchain.selectsSse(arena, io, parsed, avx2);
    const predefines = try std.mem.concat(arena, u8, &.{
        system.predefines,
        if (avx2) toolchain.avx2_predefines else "",
        toolchain.ssePredefines(sse),
        parsed.optimizationPredefines(),
        parsed.definitions.items,
    });
    const options = crucible.Options{
        .quote_directories = quote_directories,
        .directories = directories,
        .predefines = predefines,
        .cache = caches.lexical,
        .preprocessor_cache = caches.capsule,
    };
    const settings = crucible.Settings{
        .optimization = parsed.optimization,
        .optimize_size = parsed.optimize_size,
        .avx2 = avx2,
        .emit = .object,
        .pic = parsed.pic,
        .keep_frame_pointer = parsed.keep_frame_pointer,
        .stack_protector = parsed.stack_protector,
        .cet = parsed.cet,
        .debug = parsed.debug,
        .check_overflow = parsed.check_overflow,
        .check_bounds = parsed.check_bounds,
        .check_null = parsed.check_null,
        .c89 = parsed.c89(),
        .wrap_signed = parsed.wrap_signed,
        .strict_aliasing = parsed.strict_aliasing,
        .sse = sse,
        .visibility = parsed.visibility,
        .warnings_are_errors = parsed.warnings_are_errors,
        .semantic_cache = caches.semantic,
        .verify_capsules = verify_capsules,
    };
    return .{
        .source = source,
        .object = output,
        .options = options,
        .settings = settings,
        .dependencies_mode = parsed.dependencies,
        .system_dependencies = parsed.system_dependencies,
        .excluded_directories = excluded_directories,
        .dependency_file = try optionalResolvedPath(arena, directory, parsed.dependency_file),
        .dependency_target = parsed.dependency_target,
        .phony_dependencies = parsed.phony_dependencies,
    };
}

fn parseLinkPlan(arena: std.mem.Allocator, io: std.Io, path: []const u8, cwd: []const u8) !?LinkPlan {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| {
        report("cannot read link plan {s}: {s}", .{ path, @errorName(err) });
        return null;
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| {
        report("invalid link plan JSON in {s}: {s}", .{ path, @errorName(err) });
        return null;
    };
    if (root != .object) {
        report("link plan must be a JSON object", .{});
        return null;
    }
    const object = root.object;
    const output_text = jsonString(object, "output") orelse {
        report("link plan is missing output", .{});
        return null;
    };
    if (output_text.len == 0) {
        report("link plan output is empty", .{});
        return null;
    }
    const constants = object.get("inputs") orelse {
        report("link plan is missing inputs", .{});
        return null;
    };
    if (constants != .array) {
        report("link plan inputs must be an array", .{});
        return null;
    }
    const plan_directory = std.fs.path.dirname(path) orelse cwd;
    const output = try resolvePath(arena, plan_directory, output_text);
    var inputs: std.ArrayList([]const u8) = .empty;
    for (constants.array.items) |item| {
        if (item != .string) {
            report("link plan inputs must be strings", .{});
            return null;
        }
        if (item.string.len == 0) {
            report("link plan inputs must not be empty", .{});
            return null;
        }
        if (item.string[0] == '-') {
            try inputs.append(arena, item.string);
        } else {
            try inputs.append(arena, try resolvePath(arena, plan_directory, item.string));
        }
    }
    var flags: std.ArrayList([]const u8) = .empty;
    if (object.get("flags")) |flag_value| {
        if (flag_value != .array) {
            report("link plan flags must be an array", .{});
            return null;
        }
        for (flag_value.array.items) |item| {
            if (item != .string) {
                report("link plan flags must be strings", .{});
                return null;
            }
            try flags.append(arena, item.string);
        }
    }
    return .{ .output = output, .flags = flags.items, .inputs = inputs.items };
}

fn rewriteArguments(arena: std.mem.Allocator, args: []const []const u8, directory: []const u8) ![]const []const u8 {
    const path_options = [_][]const u8{ "-include", "-iquote", "-isystem", "-MF", "-I", "-o" };
    var transformed: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < args.len) {
        const argument = args[index];
        index += 1;
        var matched = false;
        for (path_options) |option| {
            if (std.mem.eql(u8, argument, option)) {
                if (index >= args.len) return error.MissingValue;
                const resolved = try resolvePath(arena, directory, args[index]);
                try transformed.append(arena, option);
                try transformed.append(arena, resolved);
                index += 1;
                matched = true;
                break;
            }
            if (std.mem.startsWith(u8, argument, option) and argument.len > option.len) {
                const value = argument[option.len..];
                const resolved = try resolvePath(arena, directory, value);
                try transformed.append(arena, try std.mem.concat(arena, u8, &.{ option, resolved }));
                matched = true;
                break;
            }
        }
        if (!matched) try transformed.append(arena, argument);
    }
    return transformed.items;
}

fn resolveDirectories(arena: std.mem.Allocator, base: []const u8, directories: []const []const u8) ![]const []const u8 {
    const result = try arena.alloc([]const u8, directories.len);
    for (directories, result) |directory, *dest| {
        dest.* = try resolvePath(arena, base, directory);
    }
    return result;
}

fn optionalResolvedPath(arena: std.mem.Allocator, base: []const u8, path: ?[]const u8) !?[]const u8 {
    const found = path orelse return null;
    if (found.len == 0) return null;
    return try resolvePath(arena, base, found);
}

pub fn resolvePath(arena: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(arena, &.{path});
    return std.fs.path.resolveAlloc(arena, &.{ base, path });
}

fn splitCommand(arena: std.mem.Allocator, output: *std.ArrayList([]const u8), text: []const u8) !void {
    var current: std.ArrayList(u8) = .empty;
    var quote: ?u8 = null;
    var escaped = false;
    var started = false;
    for (text) |byte| {
        if (escaped) {
            try current.append(arena, byte);
            escaped = false;
            started = true;
            continue;
        }
        if (quote) |delimiter| {
            if (byte == delimiter) {
                quote = null;
                continue;
            }
            if (byte == '\\' and delimiter == '"') {
                escaped = true;
                continue;
            }
            try current.append(arena, byte);
            continue;
        }
        if (byte == '\\') {
            escaped = true;
            started = true;
            continue;
        }
        if (byte == '\'' or byte == '"') {
            quote = byte;
            started = true;
            continue;
        }
        if (std.ascii.isWhitespace(byte)) {
            if (started) {
                try output.append(arena, try current.toOwnedSlice(arena));
                started = false;
            }
            continue;
        }
        try current.append(arena, byte);
        started = true;
    }
    if (escaped) try current.append(arena, '\\');
    if (quote != null) return error.UnterminatedQuote;
    if (started) try output.append(arena, try current.toOwnedSlice(arena));
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

pub fn report(comptime format: []const u8, args: anytype) void {
    std.debug.print("crucible: project: " ++ format ++ "\n", args);
}
