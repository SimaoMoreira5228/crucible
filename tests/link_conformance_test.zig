const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

fn expectObject(result: crucible.Result) ![]const u8 {
    return switch (result) {
        .object => |bytes| bytes,
        .failed => |diagnostic| {
            std.debug.print("compile failed: {s}:{d}: {s}\n", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            });
            return error.TestUnexpectedResult;
        },
    };
}

fn toolAvailable(arena: std.mem.Allocator, name: []const u8) bool {
    const result = std.process.run(arena, std.testing.io, .{ .argv = &.{ name, "--version" } }) catch return false;
    return result.term.success();
}

fn expectCommand(arena: std.mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            argv[0],
            result.term,
            result.stdout,
            result.stderr,
        });
        return error.ToolFailed;
    }
}

const Captured = struct {
    stdout: []const u8,
    stderr: []const u8,
};

fn runCapture(arena: std.mem.Allocator, argv: []const []const u8) !Captured {
    const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("command failed: {s} {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            argv[0],
            result.term,
            result.stdout,
            result.stderr,
        });
        return error.ToolFailed;
    }
    return .{ .stdout = result.stdout, .stderr = result.stderr };
}

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn compileCrucible(arena: std.mem.Allocator, path: []const u8, source: []const u8, settings: crucible.Settings) ![]const u8 {
    return expectObject(try crucible.compile(
        gpa,
        arena,
        std.testing.io,
        path,
        source,
        .{},
        settings,
    ));
}

fn compileToolSource(
    arena: std.mem.Allocator,
    tool: []const u8,
    args: []const []const u8,
    source_path: []const u8,
    source: []const u8,
    output_path: []const u8,
) !void {
    try writeFile(source_path, source);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ tool, "-std=c11", "-O2" });
    try argv.appendSlice(arena, args);
    try argv.appendSlice(arena, &.{ "-c", source_path, "-o", output_path });
    try expectCommand(arena, argv.items);
}

fn compileSystemObject(
    arena: std.mem.Allocator,
    tool: []const u8,
    root: []const u8,
    base: []const u8,
    source: []const u8,
    flags: []const []const u8,
) ![]const u8 {
    _ = root;
    const source_path = try std.fmt.allocPrint(arena, "{s}.c", .{base});
    const object_path = try std.fmt.allocPrint(arena, "{s}.o", .{base});
    try compileToolSource(arena, tool, flags, source_path, source, object_path);
    return object_path;
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

const SectionInfo = struct {
    offset: usize,
    size: usize,
    link: u32,
};

fn sectionInfo(bytes: []const u8, wanted: []const u8) ?SectionInfo {
    if (bytes.len < 64) return null;
    const shoff: usize = @intCast(readU64(bytes, 40));
    const shentsize: usize = readU16(bytes, 58);
    const shnum: usize = readU16(bytes, 60);
    const shstrndx: usize = readU16(bytes, 62);
    if (shentsize < 64 or shnum == 0 or shoff + shentsize * shnum > bytes.len or shstrndx >= shnum) return null;
    const shstr_offset: usize = @intCast(readU64(bytes, shoff + shstrndx * shentsize + 24));
    const shstr_size: usize = @intCast(readU64(bytes, shoff + shstrndx * shentsize + 32));
    if (shstr_offset + shstr_size > bytes.len) return null;
    for (1..shnum) |index| {
        const base = shoff + index * shentsize;
        const name_off: usize = readU32(bytes, base);
        if (name_off >= shstr_size) continue;
        const names = bytes[shstr_offset .. shstr_offset + shstr_size];
        const end = std.mem.indexOfScalarPos(u8, names, name_off, 0) orelse continue;
        const name = names[name_off..end];
        if (!std.mem.eql(u8, name, wanted)) continue;
        return .{
            .offset = @intCast(readU64(bytes, base + 24)),
            .size = @intCast(readU64(bytes, base + 32)),
            .link = readU32(bytes, base + 40),
        };
    }
    return null;
}

fn symbolVisibility(bytes: []const u8, wanted: []const u8) ?u8 {
    const dynsym = sectionInfo(bytes, ".dynsym") orelse return null;
    const dynstr = sectionInfo(bytes, ".dynstr") orelse return null;
    if (dynsym.offset + dynsym.size > bytes.len or dynstr.offset + dynstr.size > bytes.len) return null;
    var offset = dynsym.offset;
    while (offset + 24 <= dynsym.offset + dynsym.size) : (offset += 24) {
        const name_off = readU32(bytes, offset);
        if (name_off >= dynstr.size) continue;
        const start = dynstr.offset + name_off;
        const end = std.mem.indexOfScalarPos(u8, bytes, start, 0) orelse return null;
        if (!std.mem.eql(u8, bytes[start..end], wanted)) continue;
        return bytes[offset + 5] & 3;
    }
    return null;
}

const shared_provider =
    \\__attribute__((visibility("hidden"))) long hidden_data = 11;
    \\__attribute__((visibility("hidden"))) long hidden_fn(long x) { return x + hidden_data; }
    \\__attribute__((visibility("protected"))) long protected_fn(long x) { return x + 3; }
    \\long public_data = 5;
    \\long public_fn(long x) { return hidden_fn(x) + protected_fn(x) + public_data; }
    \\
;

const shared_caller =
    \\extern long public_data;
    \\long public_fn(long x);
    \\long lib_entry(long x) { return public_fn(x) + public_data; }
    \\
;

const shared_harness =
    \\#include <dlfcn.h>
    \\#include <stdlib.h>
    \\int main(int argc, char **argv) {
    \\    if (argc != 3) return 20;
    \\    void *handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    \\    if (!handle) return 1;
    \\    long (*entry)(long) = 0;
    \\    *(void **)(&entry) = dlsym(handle, "lib_entry");
    \\    if (!entry) return 2;
    \\    if (entry(4) != strtol(argv[2], 0, 0)) return 3;
    \\    if (dlsym(handle, "hidden_fn") != 0 || dlsym(handle, "hidden_data") != 0) return 4;
    \\    if (dlsym(handle, "protected_fn") == 0 || dlsym(handle, "public_fn") == 0) return 5;
    \\    return 0;
    \\}
    \\
;

fn checkSharedLibrary(arena: std.mem.Allocator, harness: []const u8, library: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, library, arena, .limited(16 * 1024 * 1024));
    const public_visibility = symbolVisibility(bytes, "public_fn") orelse return error.TestUnexpectedResult;
    const protected_visibility = symbolVisibility(bytes, "protected_fn") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), public_visibility);
    try std.testing.expectEqual(@as(u8, 3), protected_visibility);
    if (symbolVisibility(bytes, "hidden_fn")) |hidden_visibility| {
        try std.testing.expectEqual(@as(u8, 2), hidden_visibility);
    }
    if (symbolVisibility(bytes, "hidden_data")) |hidden_visibility| {
        try std.testing.expectEqual(@as(u8, 2), hidden_visibility);
    }
    try expectCommand(arena, &.{ harness, library, "32" });
}

test "PIC objects and symbol visibility match GCC and Clang shared libraries" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    if (!toolAvailable(arena, "cc")) return error.SkipZigTest;

    const harness_source = try std.fs.path.join(arena, &.{ root, "shared_harness.c" });
    const harness_path = try std.fs.path.join(arena, &.{ root, "shared_harness" });
    try writeFile(harness_source, shared_harness);
    try expectCommand(arena, &.{ "cc", "-O2", harness_source, "-ldl", "-o", harness_path });

    const crucible_provider = try compileCrucible(arena, "shared_provider.c", shared_provider, .{ .optimization = 2, .pic = true });
    const crucible_caller = try compileCrucible(arena, "shared_caller.c", shared_caller, .{ .optimization = 2, .pic = true });
    try std.testing.expect(crucible.image.capabilities(.x86_64_linux, .shared_library) == null);
    try std.testing.expect(std.mem.indexOf(u8, crucible_provider, ".init_array") == null);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const provider_path = try std.fs.path.join(arena, &.{ work, "provider.o" });
        const caller_path = try std.fs.path.join(arena, &.{ work, "caller.o" });
        const provider_source = try std.fs.path.join(arena, &.{ work, "provider.c" });
        const caller_source = try std.fs.path.join(arena, &.{ work, "caller.c" });

        try compileToolSource(arena, tool, &.{"-fPIC"}, provider_source, shared_provider, provider_path);
        try compileToolSource(arena, tool, &.{"-fPIC"}, caller_source, shared_caller, caller_path);
        const crucible_provider_path = try std.fs.path.join(arena, &.{ work, "crucible_provider.o" });
        const crucible_caller_path = try std.fs.path.join(arena, &.{ work, "crucible_caller.o" });
        try writeFile(crucible_provider_path, crucible_provider);
        try writeFile(crucible_caller_path, crucible_caller);

        const lib_system_provider = try std.fs.path.join(arena, &.{ work, "lib_system_provider.so" });
        try expectCommand(arena, &.{ "cc", "-shared", "-O2", provider_path, crucible_caller_path, "-o", lib_system_provider });
        try checkSharedLibrary(arena, harness_path, lib_system_provider);

        const lib_crucible_provider = try std.fs.path.join(arena, &.{ work, "lib_crucible_provider.so" });
        try expectCommand(arena, &.{ "cc", "-shared", "-O2", crucible_provider_path, caller_path, "-o", lib_crucible_provider });
        try checkSharedLibrary(arena, harness_path, lib_crucible_provider);
        tested += 1;
    }
    try std.testing.expect(tested > 0);

    for ([_][]const u8{
        "__attribute__((visibility(\"internal\"))) long f(void) { return 0; }",
        "__attribute__((constructor(120))) void f(void) {}",
        "int value __attribute__((constructor));",
    }) |source| {
        const result = try crucible.compile(gpa, arena, std.testing.io, "bad.c", source, .{}, .{});
        try std.testing.expect(result == .failed);
    }
}

const ctor_events =
    \\extern void mark_constructor(void);
    \\extern void mark_destructor(void);
    \\extern void mark_main(void);
    \\__attribute__((constructor)) static void cr_constructor(void) { mark_constructor(); }
    \\__attribute__((destructor)) static void cr_destructor(void) { mark_destructor(); }
    \\int main(void) { mark_main(); return 0; }
    \\
;

const system_events =
    \\extern void mark_constructor(void);
    \\extern void mark_destructor(void);
    \\extern void mark_main(void);
    \\__attribute__((constructor)) static void sys_constructor(void) { mark_constructor(); }
    \\__attribute__((destructor)) static void sys_destructor(void) { mark_destructor(); }
    \\int main(void) { mark_main(); return 0; }
    \\
;

const system_marks =
    \\static void mark(char c) {
    \\    __asm__ volatile("syscall" :: "a"(1L), "D"(1L), "S"(&c), "d"(1L) : "rcx", "r11", "memory");
    \\}
    \\void mark_constructor(void) { mark('C'); }
    \\void mark_destructor(void) { mark('D'); }
    \\void mark_main(void) { mark('M'); }
    \\
;

test "constructors and destructors match GCC, Clang and the integrated runtime" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    if (!toolAvailable(arena, "cc")) return error.SkipZigTest;

    const crucible_events = try compileCrucible(arena, "ctor_events.c", ctor_events, .{ .optimization = 2 });
    const caps = crucible.image.capabilities(.x86_64_linux, .freestanding_exit_main) orelse return error.TestUnexpectedResult;
    try std.testing.expect(caps.constructors and caps.archives and caps.weak and !caps.comdat);

    var tested: usize = 0;
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const marks_path = try std.fs.path.join(arena, &.{ work, "marks.o" });
        try compileToolSource(
            arena,
            tool,
            &.{ "-ffreestanding", "-fno-pic", "-fno-pie", "-fno-asynchronous-unwind-tables", "-fno-stack-protector", "-fno-common" },
            try std.fs.path.join(arena, &.{ work, "marks.c" }),
            system_marks,
            marks_path,
        );
        const marks = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, marks_path, arena, .limited(1024 * 1024));

        const events_path = try std.fs.path.join(arena, &.{ work, "events.o" });
        try writeFile(events_path, crucible_events);
        const clean_path = try std.fs.path.join(arena, &.{ work, "clean" });
        try expectCommand(arena, &.{ "cc", "-no-pie", "-O2", events_path, marks_path, "-o", clean_path });
        const clean_output = try runCapture(arena, &.{clean_path});
        try std.testing.expectEqualStrings("CMD", clean_output.stdout);

        const integrated = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{ .{ .object = crucible_events }, .{ .object = marks } },
        });
        const integrated_path = try std.fs.path.join(arena, &.{ work, "integrated" });
        try writeFile(integrated_path, integrated.image);
        try std.Io.Dir.cwd().setFilePermissions(std.testing.io, integrated_path, .fromMode(0o755), .{});
        const integrated_output = try runCapture(arena, &.{integrated_path});
        try std.testing.expectEqualStrings("CMD", integrated_output.stdout);

        const system_events_path = try std.fs.path.join(arena, &.{ work, "system_events.o" });
        try compileToolSource(
            arena,
            tool,
            &.{ "-ffreestanding", "-fno-pic", "-fno-pie", "-fno-asynchronous-unwind-tables", "-fno-stack-protector", "-fno-common" },
            try std.fs.path.join(arena, &.{ work, "system_events.c" }),
            system_events,
            system_events_path,
        );
        const system_events_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, system_events_path, arena, .limited(1024 * 1024));
        const system_integrated = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{ .{ .object = system_events_bytes }, .{ .object = marks } },
        });
        const system_image_path = try std.fs.path.join(arena, &.{ work, "system_integrated" });
        try writeFile(system_image_path, system_integrated.image);
        try std.Io.Dir.cwd().setFilePermissions(std.testing.io, system_image_path, .fromMode(0o755), .{});
        const system_output = try runCapture(arena, &.{system_image_path});
        try std.testing.expectEqualStrings("CMD", system_output.stdout);
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}

const debug_pic_source =
    \\extern long extra_fn(long);
    \\long hidden_value = 5;
    \\__attribute__((visibility("hidden"))) long hidden_fn(long x) { return x * 3; }
    \\__attribute__((visibility("protected"))) long protected_fn(long x) { return x + 4; }
    \\long debug_chain(long x) { return hidden_fn(x) + protected_fn(x) + hidden_value + extra_fn(0); }
    \\int main(void) { return debug_chain(4) == 26 ? 0 : 1; }
    \\
;

const companion_source =
    \\long extra_value = 1;
    \\long extra_fn(long x) { return x + extra_value; }
    \\
;

const unwind_provider =
    \\int unwind_probe(void);
    \\int unwind_inner(int x) { return unwind_probe() + x; }
    \\int unwind_outer(int x) { return unwind_inner(x + 1); }
    \\
;

const unwind_harness =
    \\#include <stdio.h>
    \\#include <unwind.h>
    \\static int frames;
    \\static _Unwind_Reason_Code callback(struct _Unwind_Context *context, void *argument) {
    \\    (void)context;
    \\    (void)argument;
    \\    frames++;
    \\    return _URC_NO_REASON;
    \\}
    \\int unwind_probe(void) {
    \\    frames = 0;
    \\    _Unwind_Backtrace(callback, 0);
    \\    return frames;
    \\}
    \\extern int unwind_outer(int);
    \\int main(void) {
    \\    int count = unwind_outer(1);
    \\    if (count < 4) return 1;
    \\    printf("%d\n", count);
    \\    return 0;
    \\}
    \\
;

test "PIC debug and unwind metadata survive integrated and system linking" {
    try std.testing.expect(builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, arena);
    const root = try std.fs.path.join(arena, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..] });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    if (!toolAvailable(arena, "cc")) return error.SkipZigTest;

    const crucible_debug = try compileCrucible(
        arena,
        "debug_pic.c",
        debug_pic_source,
        .{ .optimization = 2, .pic = true, .debug = true },
    );
    try std.testing.expect(std.mem.indexOf(u8, crucible_debug, ".debug_line") != null);
    try std.testing.expect(std.mem.indexOf(u8, crucible_debug, ".eh_frame") != null);

    var tested: usize = 0;
    const readelf_available = toolAvailable(arena, "readelf");
    for ([_][]const u8{ "gcc", "clang" }) |tool| {
        if (!toolAvailable(arena, tool)) continue;
        const work = try std.fs.path.join(arena, &.{ root, tool });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, work);
        const companion_path = try compileSystemObject(
            arena,
            tool,
            work,
            try std.fs.path.join(arena, &.{ work, "companion" }),
            companion_source,
            &.{ "-O2", "-g", "-fPIC", "-fno-stack-protector" },
        );
        const companion = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, companion_path, arena, .limited(1024 * 1024));
        const linked = try crucible.image.link(arena, .{
            .target = .x86_64_linux,
            .profile = .freestanding_exit_main,
            .inputs = &.{ .{ .object = crucible_debug }, .{ .object = companion } },
        });
        const image_path = try std.fs.path.join(arena, &.{ work, "debug_image" });
        try writeFile(image_path, linked.image);
        try std.Io.Dir.cwd().setFilePermissions(std.testing.io, image_path, .fromMode(0o755), .{});
        try expectCommand(arena, &.{image_path});
        try std.testing.expect(std.mem.indexOf(u8, linked.image, ".debug_line") != null);
        try std.testing.expect(std.mem.indexOf(u8, linked.image, ".eh_frame") != null);
        if (readelf_available) {
            const lines = try runCapture(arena, &.{ "readelf", "-W", "--debug-dump=decodedline", image_path });
            try std.testing.expect(std.mem.indexOf(u8, lines.stdout, "debug_pic.c") != null);
            try std.testing.expect(std.mem.indexOf(u8, lines.stdout, "companion.c") != null);
            const frames = try runCapture(arena, &.{ "readelf", "-W", "--debug-dump=frames", image_path });
            try std.testing.expect(std.mem.indexOf(u8, frames.stdout, "FDE") != null);
        }

        const provider_path = try compileSystemObject(
            arena,
            tool,
            work,
            try std.fs.path.join(arena, &.{ work, "unwind_provider" }),
            unwind_provider,
            &.{ "-O0", "-fno-pic", "-fno-pie", "-fno-stack-protector" },
        );
        const harness_source = try std.fs.path.join(arena, &.{ work, "unwind_harness.c" });
        try writeFile(harness_source, unwind_harness);
        const system_exe = try std.fs.path.join(arena, &.{ work, "unwind_system" });
        try expectCommand(arena, &.{ tool, "-O2", "-no-pie", harness_source, provider_path, "-o", system_exe });
        const system_output = try runCapture(arena, &.{system_exe});

        const crucible_provider = try compileCrucible(arena, "unwind_provider.c", unwind_provider, .{ .optimization = 0 });
        const crucible_provider_path = try std.fs.path.join(arena, &.{ work, "crucible_unwind_provider.o" });
        try writeFile(crucible_provider_path, crucible_provider);
        const crucible_exe = try std.fs.path.join(arena, &.{ work, "unwind_crucible" });
        try expectCommand(arena, &.{ tool, "-O2", "-no-pie", harness_source, crucible_provider_path, "-o", crucible_exe });
        const crucible_output = try runCapture(arena, &.{crucible_exe});
        try std.testing.expectEqualStrings(system_output.stdout, crucible_output.stdout);
        const count = std.fmt.parseInt(u32, std.mem.trim(u8, crucible_output.stdout, " \r\n"), 10) catch return error.TestUnexpectedResult;
        try std.testing.expect(count >= 4);
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}
