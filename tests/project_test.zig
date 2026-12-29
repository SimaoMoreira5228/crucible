const std = @import("std");
const crucible = @import("crucible");
const project = @import("project");

const gpa = std.testing.allocator;

test "project build compiles manifests with deterministic workers and explicit link plan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "include");
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/math.h",
        .data =
        \\#ifndef MATH_H
        \\#define MATH_H
        \\#define BASE 20
        \\static inline int twice(int x) {
        \\  return x * 2;
        \\}
        \\#endif
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "lib.c",
        .data =
        \\#include <math.h>
        \\int helper(void) {
        \\  return twice(BASE) / 2;
        \\}
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "main.c",
        .data =
        \\#include <math.h>
        \\int helper(void);
        \\int main(void) {
        \\  return helper() == 20 ? 0 : 1;
        \\}
        ,
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "link.json" });

    const commands_json = try std.fmt.allocPrint(arena,
        \\[
        \\  {{
        \\    "directory": "{s}",
        \\    "file": "lib.c",
        \\    "output": "build/lib.o",
        \\    "arguments": ["cc", "-O2", "-fcheck=overflow", "-I", "include", "-c", "lib.c"]
        \\  }},
        \\  {{
        \\    "directory": "{s}",
        \\    "file": "main.c",
        \\    "command": "cc -O2 -Iinclude -c main.c -o build/main.o"
        \\  }}
        \\]
    , .{ root, root });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "compile_commands.json", .data = commands_json });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "link.json",
        .data =
        \\{
        \\  "output": "build/app",
        \\  "flags": ["-Wl,--no-undefined"],
        \\  "inputs": ["build/lib.o", "build/main.o", "-Wl,--as-needed"]
        \\}
        ,
    });

    const one = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j1" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &one));
    const lib_one = try tmp.dir.readFileAlloc(std.testing.io, "build/lib.o", arena, .unlimited);
    const main_one = try tmp.dir.readFileAlloc(std.testing.io, "build/main.o", arena, .unlimited);
    const app_one = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);

    const many = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j4" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &many));
    const lib_many = try tmp.dir.readFileAlloc(std.testing.io, "build/lib.o", arena, .unlimited);
    const main_many = try tmp.dir.readFileAlloc(std.testing.io, "build/main.o", arena, .unlimited);
    const app_many = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);
    try std.testing.expectEqualSlices(u8, lib_one, lib_many);
    try std.testing.expectEqualSlices(u8, main_one, main_many);
    try std.testing.expectEqualSlices(u8, app_one, app_many);

    const semantic_dir = try std.fs.path.join(arena, &.{ root, "semantic" });
    const verified = [_][]const u8{
        "build",
        commands_path,
        "--link-plan",
        link_path,
        "-j1",
        "--verify-capsules",
        "--semantic-cache-dir",
        semantic_dir,
    };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &verified));
    const app_verified = try tmp.dir.readFileAlloc(std.testing.io, "build/app", arena, .unlimited);
    try std.testing.expectEqualSlices(u8, app_one, app_verified);

    const app_path = try std.fs.path.join(arena, &.{ root, "build/app" });
    const run = try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} });
    try std.testing.expect(run.term.success());
}

test "project build rejects malformed manifests and incomplete link plans" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "compile_commands.json",
        .data = "[]",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad_link.json",
        .data = "{\"output\":\"build/app\",\"inputs\":\"not-an-array\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad_commands.json",
        .data = "[{\"directory\":\".\",\"file\":\"a.c\"}]",
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const bad_commands = try std.fs.path.join(arena, &.{ root, "bad_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "bad_link.json" });

    const missing_plan = [_][]const u8{ "build", commands_path, "--link-plan", link_path };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &missing_plan));
    const missing_args = [_][]const u8{ "build", bad_commands, "--link-plan", link_path };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &missing_args));

    const bad_args = [_][]const u8{ "build", commands_path, "--link-plan" };
    try std.testing.expect(!try project.run(gpa, std.testing.io, arena, &bad_args));
}

test "session store validates dependency edits, probes, corruption, and bounds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "header.h", .data = "int value = 1;\n" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const header_path = try std.fs.path.join(arena, &.{ root, "header.h" });
    const probe_path = try std.fs.path.join(arena, &.{ root, "new.h" });
    const session_dir = try std.fs.path.join(arena, &.{ root, "session" });

    var store = try project.Session.Store.initWithLimits(gpa, std.testing.io, session_dir, .{
        .max_entry_bytes = 1024,
        .max_entries = 2,
        .max_total_bytes = 4096,
    });
    defer store.deinit();

    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const settings = crucible.Settings{};
    const key_one = project.Session.entryKey("main.c", "int main(void) { return 0; }", options, settings);
    const dependencies = (try project.Session.collectDependencies(arena, std.testing.io, &.{header_path})).?;
    try std.testing.expectEqual(@as(usize, 1), dependencies.len);
    const probes = [_]crucible.IncludeProbe{
        .{
            .name = "header.h",
            .angled = true,
            .next = false,
            .found = true,
            .from_path = "main.c",
            .from_directory = null,
            .resolved_path = header_path,
        },
        .{
            .name = "new.h",
            .angled = true,
            .next = false,
            .found = false,
            .from_path = "main.c",
            .from_directory = null,
            .resolved_path = null,
        },
    };
    try store.store(key_one, "OBJECT-ONE", dependencies, &probes, &.{});

    {
        const loaded = (try store.load(arena, key_one)).?;
        try std.testing.expectEqualStrings("OBJECT-ONE", loaded.object);
        try std.testing.expect(try project.Session.validate(arena, std.testing.io, loaded, options));
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "header.h", .data = "int value = 2;\n" });
    {
        const loaded = (try store.load(arena, key_one)).?;
        try std.testing.expect(!try project.Session.validate(arena, std.testing.io, loaded, options));
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "header.h", .data = "int value = 1;\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "new.h", .data = "int new_value;\n" });
    {
        const loaded = (try store.load(arena, key_one)).?;
        try std.testing.expect(!try project.Session.validate(arena, std.testing.io, loaded, options));
    }
    try tmp.dir.deleteFile(std.testing.io, "new.h");
    {
        const loaded = (try store.load(arena, key_one)).?;
        try std.testing.expect(try project.Session.validate(arena, std.testing.io, loaded, options));
    }

    {
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, session_dir, .{ .iterate = true });
        defer directory.close(std.testing.io);
        var iterator = directory.iterate();
        const entry = (try iterator.next(std.testing.io)) orelse return error.TestUnexpectedResult;
        const entry_path = try std.fs.path.join(arena, &.{ session_dir, entry.name });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = entry_path, .data = "corrupt session" });
    }
    try std.testing.expect((try store.load(arena, key_one)) == null);
    try store.store(key_one, "OBJECT-ONE", dependencies, &probes, &.{});
    {
        const loaded = (try store.load(arena, key_one)).?;
        try std.testing.expect(try project.Session.validate(arena, std.testing.io, loaded, options));
    }

    const checked_key = project.Session.entryKey(
        "main.c",
        "int main(void) { return 0; }",
        options,
        .{ .check_overflow = true },
    );
    try std.testing.expect(!std.mem.eql(u8, &key_one, &checked_key));
    const key_two = project.Session.entryKey("two.c", "int two;", options, settings);
    const key_three = project.Session.entryKey("three.c", "int three;", options, settings);
    try store.store(key_two, "OBJECT-TWO", &.{}, &probes, &.{});
    try store.store(key_three, "OBJECT-THREE", &.{}, &probes, &.{});
    const stats = store.stats();
    try std.testing.expect(stats.entries <= 2);
    try std.testing.expect(stats.bytes <= 4096);
    const large = try arena.alloc(u8, 2048);
    @memset(large, 'x');
    try store.store(project.Session.entryKey("large.c", "int large;", options, settings), large, &.{}, &.{}, &.{});
    try std.testing.expect(store.stats().entries <= 2);
    _ = probe_path;
}

test "session entries keep the warnings of the compile that made them" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const directory = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });
    var store = try project.Session.Store.init(gpa, std.testing.io, directory);
    defer store.deinit();
    const key = project.Session.entryKey("warns.c", "int x;", .{}, .{});
    const warning = crucible.Warning{ .path = "warns.c", .line = 7, .message = "something odd" };
    try store.store(key, "OBJECT", &.{}, &.{}, &.{warning});

    const entry = (try store.load(arena, key)).?;
    try std.testing.expectEqual(1, entry.warnings.len);
    try std.testing.expectEqualStrings("warns.c", entry.warnings[0].path);
    try std.testing.expectEqual(7, entry.warnings[0].line);
    try std.testing.expectEqualStrings("something odd", entry.warnings[0].message);
}

test "project session reuses clean-equivalent artifacts across edits and corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "include");
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/config.h",
        .data = "#define BASE 20\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "lib.c",
        .data = "#include <config.h>\nint helper(void) { return BASE; }\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "main.c",
        .data =
        \\#include <config.h>
        \\int helper(void);
        \\int main(void) { return helper() == BASE ? 0 : 1; }
        ,
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "link.json" });
    const session_dir = try std.fs.path.join(arena, &.{ root, "session" });
    const app_path = try std.fs.path.join(arena, &.{ root, "build/app" });
    const lib_path = try std.fs.path.join(arena, &.{ root, "build/lib.o" });
    const main_path = try std.fs.path.join(arena, &.{ root, "build/main.o" });

    const commands_json = try std.fmt.allocPrint(arena,
        \\[
        \\  {{"directory":"{s}","file":"lib.c","output":"build/lib.o","arguments":["cc","-O2","-Iinclude","-c","lib.c"]}},
        \\  {{"directory":"{s}","file":"main.c","output":"build/main.o","arguments":["cc","-O2","-Iinclude","-c","main.c"]}}
        \\]
    , .{ root, root });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "compile_commands.json", .data = commands_json });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "link.json",
        .data = "{\"output\":\"build/app\",\"inputs\":[\"build/lib.o\",\"build/main.o\"]}",
    });

    const first_args = [_][]const u8{
        "build",
        commands_path,
        "--link-plan",
        link_path,
        "--session-dir",
        session_dir,
        "-j1",
    };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &first_args));
    const first_lib = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, lib_path, arena, .unlimited);
    const first_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());

    {
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, session_dir, .{ .iterate = true });
        defer directory.close(std.testing.io);
        var iterator = directory.iterate();
        var entries: usize = 0;
        while (try iterator.next(std.testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".igs")) entries += 1;
        }
        try std.testing.expect(entries >= 2);
    }

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/config.h",
        .data = "#define BASE 21\n",
    });
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &first_args));
    const edited_lib = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, lib_path, arena, .unlimited);
    const edited_main = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited);
    const edited_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expect(!std.mem.eql(u8, first_lib, edited_lib));
    try std.testing.expect(!std.mem.eql(u8, first_app, edited_app));
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());

    const clean_args = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j1" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &clean_args));
    const clean_lib = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, lib_path, arena, .unlimited);
    const clean_main = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited);
    const clean_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expectEqualSlices(u8, clean_lib, edited_lib);
    try std.testing.expectEqualSlices(u8, clean_main, edited_main);
    try std.testing.expectEqualSlices(u8, clean_app, edited_app);

    {
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, session_dir, .{ .iterate = true });
        defer directory.close(std.testing.io);
        var iterator = directory.iterate();
        while (try iterator.next(std.testing.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".igs")) continue;
            const entry_path = try std.fs.path.join(arena, &.{ session_dir, entry.name });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = entry_path, .data = "corrupt session" });
        }
    }
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &first_args));
    const recovered_lib = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, lib_path, arena, .unlimited);
    const recovered_main = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited);
    const recovered_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expectEqualSlices(u8, clean_lib, recovered_lib);
    try std.testing.expectEqualSlices(u8, clean_main, recovered_main);
    try std.testing.expectEqualSlices(u8, clean_app, recovered_app);
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &first_args));
    try std.testing.expectEqualSlices(
        u8,
        clean_app,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited),
    );
}

test "project session invalidates on newly satisfied negative include probe" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "include");
    try tmp.dir.createDirPath(std.testing.io, "build");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/config.h",
        .data =
        \\#if __has_include("optional.h")
        \\#define VALUE 2
        \\#else
        \\#define VALUE 1
        \\#endif
        \\int value(void) { return VALUE; }
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "main.c",
        .data =
        \\#include <config.h>
        \\int main(void) { return value() == VALUE ? 0 : 1; }
        ,
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    const commands_path = try std.fs.path.join(arena, &.{ root, "compile_commands.json" });
    const link_path = try std.fs.path.join(arena, &.{ root, "link.json" });
    const session_dir = try std.fs.path.join(arena, &.{ root, "session" });
    const app_path = try std.fs.path.join(arena, &.{ root, "build/app" });
    const main_path = try std.fs.path.join(arena, &.{ root, "build/main.o" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "compile_commands.json",
        .data = try std.fmt.allocPrint(
            arena,
            "[{{\"directory\":\"{s}\",\"file\":\"main.c\",\"output\":\"build/main.o\",\"arguments\":[\"cc\",\"-O2\",\"-Iinclude\",\"-c\",\"main.c\"]}}]",
            .{root},
        ),
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "link.json",
        .data = "{\"output\":\"build/app\",\"inputs\":[\"build/main.o\"]}",
    });

    const session_args = [_][]const u8{
        "build",
        commands_path,
        "--link-plan",
        link_path,
        "--session-dir",
        session_dir,
        "-j1",
    };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &session_args));
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());
    const first_main = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "include/optional.h",
        .data = "#define OPTIONAL 1\n",
    });
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &session_args));
    const probed_main = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited);
    const probed_app = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited);
    try std.testing.expect(!std.mem.eql(u8, first_main, probed_main));
    try std.testing.expect((try std.process.run(arena, std.testing.io, .{ .argv = &.{app_path} })).term.success());

    const clean_args = [_][]const u8{ "build", commands_path, "--link-plan", link_path, "-j1" };
    try std.testing.expect(try project.run(gpa, std.testing.io, arena, &clean_args));
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, arena, .unlimited),
        probed_main,
    );
    try std.testing.expectEqualSlices(
        u8,
        try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app_path, arena, .unlimited),
        probed_app,
    );
}
