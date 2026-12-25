const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.option([]const u8, "ingot-sdk", "Path to the INGOT SDK installation") orelse "../zig-out";
    const header_path = b.pathJoin(&.{ sdk, "include", "ingot.h" });
    const library_path = b.pathJoin(&.{ sdk, "lib", "libingot.a" });

    const ingot_header = b.addTranslateC(.{
        .root_source_file = b.graph.cwdRelativePath(header_path),
        .target = target,
        .optimize = optimize,
    });
    const crucible_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    crucible_mod.addImport("ingot", ingot_header.createModule());
    crucible_mod.addObjectFile(b.graph.cwdRelativePath(library_path));

    const driver_mod = b.createModule(.{
        .root_source_file = b.path("src/driver/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    driver_mod.addImport("crucible", crucible_mod);
    const driver = b.addExecutable(.{
        .name = "crucible",
        .root_module = driver_mod,
    });
    b.installArtifact(driver);

    const arguments_mod = b.createModule(.{
        .root_source_file = b.path("src/driver/arguments.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{
        "tests/lex_test.zig",
        "tests/pp_test.zig",
        "tests/parse_test.zig",
        "tests/compile_test.zig",
        "tests/arguments_test.zig",
    }) |path| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        test_mod.addImport("crucible", crucible_mod);
        test_mod.addImport("arguments", arguments_mod);
        const tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
