const std = @import("std");
const crucible = @import("crucible");
const Arguments = @import("arguments.zig").Arguments;
const toolchain = @import("toolchain.zig");
const dependencies = @import("dependencies.zig");
const project = @import("project.zig");
const sdk = @import("sdk.zig");
const sdk_image = @import("sdk_image");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const all = try init.minimal.args.toSlice(arena);
    const words = try arena.alloc([]const u8, all.len);
    for (all, words) |from, *to| to.* = from;
    if (words.len >= 2 and std.mem.eql(u8, words[1], "project")) {
        const ok = project.run(init.gpa, init.io, arena, words[2..]) catch |err| {
            std.debug.print("crucible: project build failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (!ok) std.process.exit(1);
        return;
    }
    if (words.len >= 2 and std.mem.eql(u8, words[1], "sdk")) {
        const ok = sdk.run(init.gpa, init.io, arena, words[2..]) catch |err| {
            std.debug.print("crucible: sdk image build failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (!ok) std.process.exit(1);
        return;
    }

    const parsed = try Arguments.parse(arena, words[1..]);
    var arguments = switch (parsed) {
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
    if (arguments.help) {
        try std.Io.File.stdout().writeStreamingAll(
            init.io,
            "usage: crucible [options] file.c... [-o output]\n" ++
                "  -c                 compile without linking\n" ++
                "  -E                 preprocess only\n" ++
                "  -O0..-O3           select optimization level\n" ++
                "  -fcheck=overflow,bounds,null  enable checked traps\n" ++
                "  -jN, --jobs=N      compile up to N translation units at once\n" ++
                "  --capsule-cache=DIR store validated preprocessing capsules on disk\n" ++
                "  --semantic-cache-dir=DIR store validated semantic capsules on disk\n" ++
                "  --sdk-image=DIR    load a validated immutable header capsule image\n" ++
                "  --no-lexical-cache disable shared raw-token caching\n" ++
                "  --no-capsule-cache disable shared preprocessing capsules\n" ++
                "  --no-semantic-cache disable shared semantic declaration capsules\n" ++
                "  --verify-capsules  compare capsule replays against clean preprocessing\n" ++
                "  -v, --verbose      show compiler and linker actions\n" ++
                "  crucible project build <compile_commands.json> --link-plan <link.json>\n" ++
                "  crucible sdk build --sysroot DIR --target ARCH --output IMAGE\n" ++
                "  --version          show version\n",
        );
        return;
    }
    if (arguments.version) {
        // NOTE: configure scripts read this from the standard output.
        try std.Io.File.stdout().writeStreamingAll(init.io, "crucible, a C compiler on INGOT\n");
        if (arguments.inputs.items.len == 0) return;
    }
    if (arguments.dump_machine) {
        try std.Io.File.stdout().writeStreamingAll(init.io, try toolchain.machine(arena, init.io));
        return;
    }
    if (arguments.inputs.items.len == 0 and arguments.linker.items.len == 0) {
        std.debug.print("crucible: no input files\n", .{});
        std.process.exit(1);
    }
    if (arguments.compile_only and arguments.output != null and arguments.inputs.items.len > 1) {
        std.debug.print("crucible: -o names one file, but there are several to compile\n", .{});
        std.process.exit(1);
    }

    const system = try toolchain.Toolchain.detect(arena, init.io, arguments.verbose, arguments.standard);
    const avx2 = toolchain.selectsAvx2(arena, init.io, arguments) catch |err| {
        const message = toolchain.featureError(err) orelse return err;
        std.debug.print("crucible: {s}\n", .{message});
        std.process.exit(1);
    };
    arguments.avx2 = avx2;
    const sse = try toolchain.selectsSse(arena, init.io, arguments, avx2);
    arguments.sse = sse;
    var lexical_cache = crucible.LexicalCache.init(init.gpa, init.io);
    defer lexical_cache.deinit();
    const loaded_image = if (arguments.sdk_image) |image_path| blk: {
        const cwd = try std.process.currentPathAlloc(init.io, arena);
        const resolved = if (std.fs.path.isAbsolute(image_path))
            try std.fs.path.resolveAlloc(arena, &.{image_path})
        else
            try std.fs.path.resolveAlloc(arena, &.{ cwd, image_path });
        const loaded = try sdk_image.load(
            arena,
            init.io,
            resolved,
            sdk_image.hostTarget(),
            system.predefines,
        );
        if (arguments.verbose) {
            if (loaded) |image| {
                std.debug.print(
                    "crucible: sdk image loaded: headers={d} capsules={d}\n",
                    .{ image.headers, image.capsules },
                );
            } else {
                std.debug.print("crucible: sdk image unavailable; falling back to ordinary compilation\n", .{});
            }
        }
        break :blk loaded;
    } else null;
    var capsule_cache: crucible.CapsuleCache = undefined;
    var capsule_cache_ready = false;
    defer if (capsule_cache_ready) capsule_cache.deinit();
    if (loaded_image != null and arguments.capsule_cache) {
        capsule_cache = try sdk_image.initCapsuleCache(init.gpa, init.io, loaded_image.?);
        capsule_cache_ready = true;
    } else if (arguments.capsule_cache and arguments.capsule_cache_dir != null) {
        capsule_cache = try crucible.CapsuleCache.initPersistent(init.gpa, init.io, arguments.capsule_cache_dir.?);
        capsule_cache_ready = true;
    } else {
        capsule_cache = crucible.CapsuleCache.init(init.gpa, init.io);
        capsule_cache_ready = true;
    }
    var semantic_cache = if (loaded_image != null and arguments.semantic_cache)
        try sdk_image.initSemanticCache(init.gpa, init.io, loaded_image.?)
    else if (arguments.semantic_cache and arguments.semantic_cache_dir != null)
        try crucible.SemanticCache.initPersistent(init.gpa, init.io, arguments.semantic_cache_dir.?)
    else
        crucible.SemanticCache.init(init.gpa, init.io);
    defer semantic_cache.deinit();
    const shared_semantic_cache: ?*crucible.SemanticCache = if (arguments.semantic_cache) &semantic_cache else null;
    // NOTE: a capsule kept only in memory is read by a later input, so one input has no use for it.
    const capsules_reused = loaded_image != null or arguments.capsule_cache_dir != null or arguments.inputs.items.len > 1;
    const options = crucible.Options{
        .quote_directories = arguments.quote_directories.items,
        .directories = try std.mem.concat(arena, []const u8, &.{
            arguments.include_directories.items,
            arguments.system_directories.items,
            system.directories,
        }),
        .predefines = try std.mem.concat(arena, u8, &.{
            system.predefines,
            if (avx2) toolchain.avx2_predefines else "",
            toolchain.ssePredefines(sse),
            arguments.optimizationPredefines(),
            arguments.definitions.items,
        }),
        .cache = if (arguments.lexical_cache) &lexical_cache else null,
        .preprocessor_cache = if (arguments.capsule_cache and capsules_reused) &capsule_cache else null,
    };
    if (arguments.verbose) {
        for (options.quote_directories) |path| {
            std.debug.print("crucible: quote include path: {s}\n", .{path});
        }
        for (options.directories) |path| {
            std.debug.print("crucible: include path: {s}\n", .{path});
        }
    }

    if (arguments.preprocess_only or arguments.dependencies == .instead) {
        for (arguments.inputs.items) |path| {
            if (arguments.verbose) std.debug.print("crucible: preprocessing {s}\n", .{path});
            if (!try preprocessOne(init.gpa, init.io, path, options, system, arguments, shared_semantic_cache)) std.process.exit(1);
        }
        return;
    }

    const worker_count = requestedWorkers(arguments.jobs, arguments.inputs.items.len);
    const tasks = try arena.alloc(CompileTask, arguments.inputs.items.len);
    for (arguments.inputs.items, tasks, 0..) |path, *task, index| {
        task.* = .{
            .path = path,
            .object = try objectPath(arena, path, arguments, index, tasks[0..index]),
            .results = .init(init.gpa),
        };
        if (arguments.verbose) {
            std.debug.print(
                "crucible: compiling {s} -> {s} at -O{d}{s}{s}\n",
                .{
                    path,
                    task.object,
                    arguments.optimization,
                    if (arguments.pic) " with PIC" else "",
                    if (arguments.debug) " with debug info" else "",
                },
            );
        }
    }

    var work = CompileWork{
        .next = .init(0),
        .tasks = tasks,
        .gpa = init.gpa,
        .io = init.io,
        .options = options,
        .system = system,
        .arguments = arguments,
        .semantic_cache = shared_semantic_cache,
    };
    const threads = try arena.alloc(std.Thread, worker_count - 1);
    var spawned: usize = 0;
    while (spawned < threads.len) {
        threads[spawned] = std.Thread.spawn(.{}, compileWorker, .{&work}) catch break;
        spawned += 1;
    }
    if (arguments.verbose) {
        std.debug.print(
            "crucible: compiling {d} translation units with {d} workers\n",
            .{ tasks.len, spawned + 1 },
        );
    }
    compileWorker(&work);
    for (threads[0..spawned]) |thread| thread.join();
    defer for (tasks) |*task| task.results.deinit();
    if (arguments.verbose) {
        const stats = lexical_cache.stats();
        std.debug.print(
            "crucible: lexical cache hits={d} misses={d} entries={d}\n",
            .{ stats.hits, stats.misses, stats.entries },
        );
        const caps = capsule_cache.stats();
        std.debug.print(
            "crucible: capsule cache hits={d} misses={d} entries={d}\n",
            .{ caps.hits, caps.misses, caps.entries },
        );
        const semantic = semantic_cache.stats();
        std.debug.print(
            "crucible: semantic cache hits={d} misses={d} entries={d}\n",
            .{ semantic.hits, semantic.misses, semantic.entries },
        );
    }

    var objects: std.ArrayList([]const u8) = .empty;
    var temporaries: std.ArrayList([]const u8) = .empty;
    var failed = false;
    var first_failure: ?anyerror = null;
    for (tasks) |task| {
        for (task.warnings) |warning| printWarning(warning, task.path);
        if (task.failure) |err| {
            if (first_failure == null) first_failure = err;
            failed = true;
            continue;
        }
        if (task.diagnostic) |diagnostic| {
            printDiagnostic(diagnostic, task.path);
            failed = true;
            continue;
        }
        if (arguments.verbose) {
            std.debug.print(
                "crucible: emitted {d} bytes for {s}\ncrucible: wrote {s}\n",
                .{ task.byte_count, task.path, task.object },
            );
        }
        try objects.append(arena, task.object);
        if (!arguments.compile_only) try temporaries.append(arena, task.object);
    }

    if (!failed and !arguments.compile_only) {
        try objects.appendSlice(arena, arguments.linker.items);
        failed = !try toolchain.link(
            arena,
            init.io,
            objects.items,
            arguments.output orelse "a.out",
            &.{},
            arguments.verbose,
        );
    }
    for (temporaries.items) |path| {
        std.Io.Dir.cwd().deleteFile(init.io, path) catch {};
    }
    if (first_failure) |err| return err;
    if (failed) std.process.exit(1);
}

const OwnedDiagnostic = struct {
    path: []const u8,
    line: u32,
    message: []const u8,
};

const CompileTask = struct {
    path: []const u8,
    object: []const u8,
    // NOTE: holds the diagnostics, which outlive the unit that raised them.
    results: std.heap.ArenaAllocator,
    byte_count: usize = 0,
    diagnostic: ?OwnedDiagnostic = null,
    warnings: []const OwnedDiagnostic = &.{},
    failure: ?anyerror = null,
};

const CompileWork = struct {
    next: std.atomic.Value(usize),
    tasks: []CompileTask,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: crucible.Options,
    system: toolchain.Toolchain,
    arguments: Arguments,
    semantic_cache: ?*crucible.SemanticCache,
};

fn requestedWorkers(requested: ?usize, input_count: usize) usize {
    if (input_count == 0) return 1;
    const available = std.Thread.getCpuCount() catch 1;
    const default = @max(1, available / 2);
    return @min(requested orelse default, input_count);
}

fn compileWorker(work: *CompileWork) void {
    while (true) {
        const index = work.next.fetchAdd(1, .monotonic);
        if (index >= work.tasks.len) return;

        const task = &work.tasks[index];
        compileOne(
            work.gpa,
            work.io,
            task,
            work.options,
            work.system,
            work.arguments,
            work.semantic_cache,
        ) catch |err| {
            task.failure = err;
            continue;
        };
    }
}

fn printMessage(diagnostic: anytype, fallback_path: []const u8, kind: []const u8) void {
    const path = if (diagnostic.path.len > 0) diagnostic.path else fallback_path;
    std.debug.print("{s}:{d}: {s}: {s}\n", .{ path, diagnostic.line, kind, diagnostic.message });
}

fn printDiagnostic(diagnostic: anytype, fallback_path: []const u8) void {
    printMessage(diagnostic, fallback_path, "error");
}

fn printWarning(diagnostic: anytype, fallback_path: []const u8) void {
    printMessage(diagnostic, fallback_path, "warning");
}

fn objectPath(
    arena: std.mem.Allocator,
    input: []const u8,
    arguments: Arguments,
    index: usize,
    previous: []const CompileTask,
) ![]const u8 {
    const stem = std.fs.path.stem(input);
    const extension = if (arguments.emit_ir) "ig" else "o";
    if (arguments.compile_only) {
        if (arguments.output) |output| return output;
        var suffix = index;
        var candidate = try std.fmt.allocPrint(arena, "{s}.{s}", .{ stem, extension });
        while (containsObject(previous, candidate)) {
            candidate = try std.fmt.allocPrint(arena, "{s}.{d}.{s}", .{ stem, suffix, extension });
            suffix += 1;
        }
        return candidate;
    }

    const output = arguments.output orelse "a.out";
    return std.fmt.allocPrint(arena, "{s}.{d}.{s}.tmp.o", .{ output, index, stem });
}

fn containsObject(tasks: []const CompileTask, object: []const u8) bool {
    for (tasks) |task| {
        if (std.mem.eql(u8, task.object, object)) return true;
    }
    return false;
}

fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    options: crucible.Options,
    settings: crucible.Settings,
) !RunResult {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    switch (try crucible.compile(gpa, arena, io, path, source, options, settings)) {
        .object => |bytes| return .{ .object = bytes },
        .failed => |diagnostic| return .{
            .failed = .{
                .path = diagnostic.path,
                .line = diagnostic.line,
                .message = diagnostic.message,
            },
        },
    }
}

const RunResult = union(enum) {
    object: []const u8,
    failed: OwnedDiagnostic,
};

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
    semantic_cache: ?*crucible.SemanticCache,
) !bool {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const arena = unit.allocator();
    var includes: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const settings = crucible.Settings{
        .emit = .preprocessed,
        .warnings_are_errors = arguments.warnings_are_errors,
        .includes = &includes,
        .warnings = &warnings,
        .semantic_cache = semantic_cache,
        .verify_capsules = arguments.verify_capsules,
    };
    const result = try run(gpa, arena, io, path, options, settings);
    for (warnings.items) |warning| printWarning(warning, path);
    const text = switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            printDiagnostic(diagnostic, path);
            return false;
        },
    };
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
    io: std.Io,
    task: *CompileTask,
    options: crucible.Options,
    system: toolchain.Toolchain,
    arguments: Arguments,
    semantic_cache: ?*crucible.SemanticCache,
) !void {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const memory = unit.allocator();
    const arena = memory;
    const path = task.path;
    var includes: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const settings = crucible.Settings{
        .optimization = arguments.optimization,
        .optimize_size = arguments.optimize_size,
        .avx2 = arguments.avx2 orelse false,
        .emit = if (arguments.emit_ir) .ir else .object,
        .pic = arguments.pic,
        .keep_frame_pointer = arguments.keep_frame_pointer,
        .stack_protector = arguments.stack_protector,
        .cet = arguments.cet,
        .debug = arguments.debug,
        .codegen_report = if (arguments.codegen_report) |file| try arena.dupeSentinel(u8, file, 0) else null,
        .check_overflow = arguments.check_overflow,
        .check_bounds = arguments.check_bounds,
        .check_null = arguments.check_null,
        .c89 = arguments.c89(),
        .wrap_signed = arguments.wrap_signed,
        .strict_aliasing = arguments.strict_aliasing,
        .sse = arguments.sse orelse .baseline,
        .visibility = arguments.visibility,
        .warnings_are_errors = arguments.warnings_are_errors,
        .includes = &includes,
        .warnings = &warnings,
        .semantic_cache = semantic_cache,
        .verify_capsules = arguments.verify_capsules,
    };
    const result = try run(gpa, memory, io, task.path, options, settings);
    try saveWarnings(task, warnings.items);
    const bytes = switch (result) {
        .object => |object| object,
        .failed => |diagnostic| {
            task.diagnostic = .{
                .path = try task.results.allocator().dupe(u8, diagnostic.path),
                .line = diagnostic.line,
                .message = try task.results.allocator().dupe(u8, diagnostic.message),
            };
            return;
        },
    };
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = task.object, .data = bytes });
    task.byte_count = bytes.len;
    if (arguments.dependencies != .beside) return;

    // NOTE: the rule names what the build asked for, which is the program when compiling and linking at once.
    const target = if (arguments.compile_only) task.object else arguments.output orelse "a.out";
    const file = arguments.dependency_file orelse blk: {
        const stem = if (arguments.output) |output| output[0 .. output.len - std.fs.path.extension(output).len] else std.fs.path.stem(path);
        break :blk try std.fmt.allocPrint(arena, "{s}.d", .{stem});
    };
    try emitText(io, file, try rule(memory, path, target, includes.items, system, arguments));
}

fn saveWarnings(task: *CompileTask, warnings: []const crucible.Warning) !void {
    const arena = task.results.allocator();
    const saved = try arena.alloc(OwnedDiagnostic, warnings.len);

    for (warnings, saved) |source, *dest| {
        dest.* = .{
            .path = try arena.dupe(u8, source.path),
            .line = source.line,
            .message = try arena.dupe(u8, source.message),
        };
    }

    task.warnings = saved;
}
