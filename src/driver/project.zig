const std = @import("std");
const crucible = @import("crucible");
const toolchain = @import("toolchain.zig");
const dependencies = @import("dependencies.zig");
const manifest = @import("manifest.zig");
const sdk_image = @import("sdk_image");

pub const Session = @import("session.zig");

const ProjectOptions = struct {
    commands: []const u8,
    link_plan: []const u8,
    jobs: ?usize = null,
    verbose: bool = false,
    verify_capsules: bool = false,
    lexical_cache: bool = true,
    capsule_cache: bool = true,
    capsule_cache_dir: ?[]const u8 = null,
    semantic_cache: bool = true,
    semantic_cache_dir: ?[]const u8 = null,
    sdk_image: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
};

const TaskResult = struct {
    spec: manifest.TaskSpec,
    byte_count: usize = 0,
    diagnostic: ?Diagnostic = null,
    warnings: []Diagnostic = &.{},
    failure: ?anyerror = null,
};

const Diagnostic = struct {
    path: []const u8,
    line: u32,
    message: []const u8,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !bool {
    const options = parseArguments(io, args) catch |err| {
        reportArgumentError(err);
        return false;
    };
    const project = options orelse return true;
    const cwd = try std.process.currentPathAlloc(io, arena);

    const commands_path = try manifest.resolvePath(arena, cwd, project.commands);
    const link_path = try manifest.resolvePath(arena, cwd, project.link_plan);

    const system = toolchain.Toolchain.detect(arena, io, project.verbose, null) catch |err| {
        manifest.report("cannot detect the system compiler: {s}", .{@errorName(err)});
        return false;
    };
    const loaded_image = if (project.sdk_image) |image_path| blk: {
        const resolved = try manifest.resolvePath(arena, cwd, image_path);
        const loaded = try sdk_image.load(
            arena,
            io,
            resolved,
            sdk_image.hostTarget(),
            system.predefines,
        );
        if (project.verbose) {
            if (loaded) |image| {
                std.debug.print(
                    "crucible: sdk image loaded: headers={d} capsules={d} semantic={d}\n",
                    .{ image.headers, image.capsules, image.semantic },
                );
            } else {
                std.debug.print("crucible: sdk image unavailable; falling back to ordinary compilation\n", .{});
            }
        }
        break :blk loaded;
    } else null;

    var lexical_cache = crucible.LexicalCache.init(gpa, io);
    defer lexical_cache.deinit();
    var capsule_cache: crucible.CapsuleCache = undefined;
    var capsule_ready = false;
    defer if (capsule_ready) capsule_cache.deinit();
    if (loaded_image != null and project.capsule_cache) {
        capsule_cache = try sdk_image.initCapsuleCache(gpa, io, loaded_image.?);
        capsule_ready = true;
    } else if (project.capsule_cache and project.capsule_cache_dir != null) {
        capsule_cache = try crucible.CapsuleCache.initPersistent(gpa, io, project.capsule_cache_dir.?);
        capsule_ready = true;
    } else {
        capsule_cache = crucible.CapsuleCache.init(gpa, io);
        capsule_ready = true;
    }
    var semantic_cache: crucible.SemanticCache = undefined;
    var semantic_ready = false;
    defer if (semantic_ready) semantic_cache.deinit();
    if (loaded_image != null and project.semantic_cache) {
        semantic_cache = try sdk_image.initSemanticCache(gpa, io, loaded_image.?);
        semantic_ready = true;
    } else if (project.semantic_cache and project.semantic_cache_dir != null) {
        semantic_cache = try crucible.SemanticCache.initPersistent(gpa, io, project.semantic_cache_dir.?);
        semantic_ready = true;
    } else {
        semantic_cache = crucible.SemanticCache.init(gpa, io);
        semantic_ready = true;
    }
    const caches = manifest.Caches{
        .lexical = if (project.lexical_cache) &lexical_cache else null,
        .capsule = if (project.capsule_cache) &capsule_cache else null,
        .semantic = if (project.semantic_cache) &semantic_cache else null,
    };
    var session_storage: ?Session.Store = null;
    defer if (session_storage) |*store| store.deinit();
    if (project.session_dir) |directory| {
        const resolved = try manifest.resolvePath(arena, cwd, directory);
        session_storage = try Session.Store.init(gpa, io, resolved);
    }
    const session_store: ?*Session.Store = if (session_storage) |*store| store else null;

    const parsed = try manifest.parse(
        arena,
        io,
        commands_path,
        link_path,
        cwd,
        &system,
        caches,
        project.verify_capsules,
    ) orelse return false;
    const tasks = try arena.alloc(TaskResult, parsed.specs.len);
    for (parsed.specs, tasks) |spec, *task| task.* = .{ .spec = spec };
    defer freeTasks(gpa, tasks);

    const worker_count = requestedWorkers(project.jobs, tasks.len);
    var work = Work{
        .next = .init(0),
        .tasks = tasks,
        .gpa = gpa,
        .io = io,
        .verbose = project.verbose,
        .session = session_store,
    };
    const threads = try arena.alloc(std.Thread, worker_count - 1);
    var spawned: usize = 0;
    while (spawned < threads.len) {
        threads[spawned] = std.Thread.spawn(.{}, worker, .{&work}) catch break;
        spawned += 1;
    }
    if (project.verbose) {
        std.debug.print(
            "crucible: project compiling {d} translation units with {d} workers\n",
            .{ tasks.len, spawned + 1 },
        );
    }
    worker(&work);
    for (threads[0..spawned]) |thread| thread.join();

    if (project.verbose) {
        const lexical = lexical_cache.stats();
        std.debug.print("crucible: lexical cache hits={d} misses={d} entries={d}\n", .{
            lexical.hits,
            lexical.misses,
            lexical.entries,
        });
        const caps = capsule_cache.stats();
        std.debug.print("crucible: capsule cache hits={d} misses={d} entries={d}\n", .{
            caps.hits,
            caps.misses,
            caps.entries,
        });
        const semantic = semantic_cache.stats();
        std.debug.print("crucible: semantic cache hits={d} misses={d} entries={d}\n", .{
            semantic.hits,
            semantic.misses,
            semantic.entries,
        });
        if (session_store) |store| {
            const session = store.stats();
            std.debug.print("crucible: session hits={d} misses={d} entries={d} bytes={d}\n", .{
                session.hits,
                session.misses,
                session.entries,
                session.bytes,
            });
        }
    }

    var failed = false;
    var first_failure: ?anyerror = null;
    for (tasks) |task| {
        for (task.warnings) |warning| printDiagnostic(warning, "warning", task.spec.source);
        if (task.failure) |err| {
            if (first_failure == null) first_failure = err;
            failed = true;
            continue;
        }
        if (task.diagnostic) |diagnostic| {
            printDiagnostic(diagnostic, "error", task.spec.source);
            failed = true;
            continue;
        }
        if (project.verbose) {
            std.debug.print("crucible: project wrote {s} ({d} bytes)\n", .{
                task.spec.object,
                task.byte_count,
            });
        }
    }
    if (failed) {
        if (first_failure) |err| return err;
        return false;
    }
    const linked = toolchain.linkExplicit(
        arena,
        io,
        parsed.link.flags,
        parsed.link.inputs,
        parsed.link.output,
        project.verbose,
    ) catch |err| {
        manifest.report("cannot invoke the linker: {s}", .{@errorName(err)});
        return false;
    };
    if (!linked) {
        manifest.report("linker command failed", .{});
        return false;
    }
    return true;
}

const Work = struct {
    next: std.atomic.Value(usize),
    tasks: []TaskResult,
    gpa: std.mem.Allocator,
    io: std.Io,
    verbose: bool,
    session: ?*Session.Store,
};

fn requestedWorkers(requested: ?usize, count: usize) usize {
    if (count == 0) return 1;
    const available = std.Thread.getCpuCount() catch 1;
    const default = @max(1, available / 2);
    return @min(requested orelse default, count);
}

fn worker(work: *Work) void {
    while (true) {
        const index = work.next.fetchAdd(1, .monotonic);
        if (index >= work.tasks.len) return;
        compileTask(work.gpa, work.io, &work.tasks[index], work.verbose, work.session) catch |err| {
            work.tasks[index].failure = err;
        };
    }
}

fn compileTask(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: *TaskResult,
    verbose: bool,
    session_store: ?*Session.Store,
) !void {
    var unit: std.heap.ArenaAllocator = .init(gpa);
    defer unit.deinit();
    const memory = unit.allocator();
    const source = try std.Io.Dir.cwd().readFileAlloc(io, task.spec.source, memory, .unlimited);
    var includes: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    var probes: std.ArrayList(crucible.IncludeProbe) = .empty;
    var settings = task.spec.settings;
    settings.includes = &includes;
    settings.warnings = &warnings;
    settings.probes = &probes;
    var session_key: ?[32]u8 = null;
    if (session_store) |store| {
        const key = Session.entryKey(task.spec.source, source, task.spec.options, settings);
        session_key = key;
        if (try store.load(memory, key)) |entry| {
            if (try Session.validate(memory, io, entry, task.spec.options)) {
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = task.spec.object, .data = entry.object });
                task.byte_count = entry.object.len;
                try saveWarnings(gpa, task, entry.warnings);
                store.recordHit();
                if (verbose) {
                    std.debug.print("crucible: project reused {s} -> {s}\n", .{
                        task.spec.source,
                        task.spec.object,
                    });
                }
                if (task.spec.dependencies_mode == .beside) {
                    const headers = try memory.alloc([]const u8, entry.dependencies.len);
                    for (entry.dependencies, headers) |dep, *path| path.* = dep.path;
                    try writeDependencies(io, memory, task, headers);
                }
                return;
            }
            store.recordMiss();
        } else {
            store.recordMiss();
        }
    }
    if (verbose) {
        std.debug.print("crucible: project compiling {s} -> {s}\n", .{
            task.spec.source,
            task.spec.object,
        });
    }
    const result = try crucible.compile(
        gpa,
        memory,
        io,
        task.spec.source,
        source,
        task.spec.options,
        settings,
    );
    try saveWarnings(gpa, task, warnings.items);
    const bytes = switch (result) {
        .object => |object| object,
        .failed => |diagnostic| {
            task.diagnostic = .{
                .path = try gpa.dupe(u8, diagnostic.path),
                .line = diagnostic.line,
                .message = try gpa.dupe(u8, diagnostic.message),
            };
            return;
        },
    };
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = task.spec.object, .data = bytes });
    task.byte_count = bytes.len;
    if (task.spec.dependencies_mode == .beside) try writeDependencies(io, memory, task, includes.items);
    if (session_store) |store| {
        if (session_key) |key| {
            if (try Session.collectDependencies(memory, io, includes.items)) |collected| {
                store.store(key, bytes, collected, probes.items, warnings.items) catch {};
            }
        }
    }
}

fn writeDependencies(
    io: std.Io,
    memory: std.mem.Allocator,
    task: *TaskResult,
    headers: []const []const u8,
) !void {
    const target = task.spec.dependency_target orelse task.spec.object;
    const dependency_path = task.spec.dependency_file orelse blk: {
        const extension = std.fs.path.extension(task.spec.object);
        const stem = task.spec.object[0 .. task.spec.object.len - extension.len];
        break :blk try std.fmt.allocPrint(memory, "{s}.d", .{stem});
    };
    const found = dependencies.Rule{
        .target = target,
        .source = task.spec.source,
        .headers = headers,
        .excluded = if (task.spec.system_dependencies) &.{} else task.spec.excluded_directories,
        .phony = task.spec.phony_dependencies,
    };
    const text = try found.render(memory);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dependency_path, .data = text });
}

fn saveWarnings(gpa: std.mem.Allocator, task: *TaskResult, warnings: []const crucible.Warning) !void {
    if (warnings.len == 0) return;
    const saved = try gpa.alloc(Diagnostic, warnings.len);
    var filled: usize = 0;
    errdefer {
        for (saved[0..filled]) |item| {
            gpa.free(item.path);
            gpa.free(item.message);
        }
        gpa.free(saved);
    }
    for (warnings) |warning| {
        saved[filled] = .{
            .path = try gpa.dupe(u8, warning.path),
            .line = warning.line,
            .message = try gpa.dupe(u8, warning.message),
        };
        filled += 1;
    }
    task.warnings = saved;
}

fn freeTasks(gpa: std.mem.Allocator, tasks: []TaskResult) void {
    for (tasks) |task| {
        if (task.diagnostic) |diagnostic| {
            gpa.free(diagnostic.path);
            gpa.free(diagnostic.message);
        }
        for (task.warnings) |warning| {
            gpa.free(warning.path);
            gpa.free(warning.message);
        }
        if (task.warnings.len > 0) gpa.free(task.warnings);
    }
}

fn parseArguments(io: std.Io, args: []const []const u8) !?ProjectOptions {
    if (args.len == 0) return error.MissingCommand;
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        printHelp(io);
        return null;
    }
    if (!std.mem.eql(u8, args[0], "build")) return error.UnknownCommand;

    var commands: ?[]const u8 = null;
    var link_plan: ?[]const u8 = null;
    var options = ProjectOptions{ .commands = "", .link_plan = "" };
    var index: usize = 1;
    while (index < args.len) {
        const argument = args[index];
        index += 1;
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            printHelp(io);
            return null;
        }
        if (std.mem.eql(u8, argument, "--link-plan")) {
            if (index >= args.len) return error.MissingValue;
            link_plan = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--link-plan=")) {
            link_plan = argument["--link-plan=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "-v") or std.mem.eql(u8, argument, "--verbose")) {
            options.verbose = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--verify-capsules")) {
            options.verify_capsules = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--no-lexical-cache")) {
            options.lexical_cache = false;
            continue;
        }
        if (std.mem.eql(u8, argument, "--no-capsule-cache")) {
            options.capsule_cache = false;
            continue;
        }
        if (std.mem.eql(u8, argument, "--no-semantic-cache")) {
            options.semantic_cache = false;
            continue;
        }
        if (std.mem.eql(u8, argument, "--capsule-cache")) {
            if (index >= args.len) return error.MissingValue;
            options.capsule_cache_dir = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--capsule-cache=")) {
            options.capsule_cache_dir = argument["--capsule-cache=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "--semantic-cache-dir")) {
            if (index >= args.len) return error.MissingValue;
            options.semantic_cache_dir = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--semantic-cache-dir=")) {
            options.semantic_cache_dir = argument["--semantic-cache-dir=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "--sdk-image")) {
            if (index >= args.len) return error.MissingValue;
            options.sdk_image = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--sdk-image=")) {
            options.sdk_image = argument["--sdk-image=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "--session-dir")) {
            if (index >= args.len) return error.MissingValue;
            options.session_dir = args[index];
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--session-dir=")) {
            options.session_dir = argument["--session-dir=".len..];
            continue;
        }
        if (std.mem.eql(u8, argument, "-j") or std.mem.eql(u8, argument, "--jobs")) {
            if (index >= args.len) return error.MissingValue;
            options.jobs = std.fmt.parseInt(usize, args[index], 10) catch return error.InvalidValue;
            if (options.jobs.? == 0) return error.InvalidValue;
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "-j")) {
            options.jobs = std.fmt.parseInt(usize, argument[2..], 10) catch return error.InvalidValue;
            if (options.jobs.? == 0) return error.InvalidValue;
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--jobs=")) {
            options.jobs = std.fmt.parseInt(usize, argument["--jobs=".len..], 10) catch return error.InvalidValue;
            if (options.jobs.? == 0) return error.InvalidValue;
            continue;
        }
        if (argument.len > 0 and argument[0] == '-') return error.UnsupportedOption;
        if (commands != null) return error.UnexpectedArgument;
        commands = argument;
    }
    options.commands = commands orelse return error.MissingCommands;
    options.link_plan = link_plan orelse return error.MissingLinkPlan;
    return options;
}

fn reportArgumentError(err: anyerror) void {
    const message: []const u8 = switch (err) {
        error.MissingCommand, error.UnknownCommand => "usage: crucible project build <compile_commands.json> --link-plan <link.json>",
        error.MissingCommands => "missing compile_commands.json path",
        error.MissingLinkPlan => "missing --link-plan <link.json>",
        error.MissingValue => "option requires a value",
        error.InvalidValue => "invalid job count",
        error.UnsupportedOption => "unsupported option",
        error.UnexpectedArgument => "unexpected positional argument",
        else => @errorName(err),
    };
    manifest.report("{s}", .{message});
}

fn printHelp(io: std.Io) void {
    std.Io.File.stdout().writeStreamingAll(
        io,
        "usage: crucible project build <compile_commands.json> --link-plan <link.json> [options]\n" ++
            "  -jN, --jobs=N      compile up to N translation units at once\n" ++
            "  --capsule-cache=DIR store validated preprocessing capsules on disk\n" ++
            "  --semantic-cache-dir=DIR store validated semantic capsules on disk\n" ++
            "  --sdk-image=DIR    load a validated immutable header capsule image\n" ++
            "  --session-dir=DIR  reuse validated per-TU artifacts across builds\n" ++
            "  --no-lexical-cache disable shared raw-token caching\n" ++
            "  --no-capsule-cache disable shared preprocessing capsules\n" ++
            "  --no-semantic-cache disable shared semantic declaration capsules\n" ++
            "  --verify-capsules  compare capsule replays against clean preprocessing\n" ++
            "  -v, --verbose      show compiler and linker actions\n",
    ) catch {};
}

fn printDiagnostic(diagnostic: Diagnostic, kind: []const u8, fallback: []const u8) void {
    const path = if (diagnostic.path.len > 0) diagnostic.path else fallback;
    std.debug.print("{s}:{d}: {s}: {s}\n", .{ path, diagnostic.line, kind, diagnostic.message });
}
