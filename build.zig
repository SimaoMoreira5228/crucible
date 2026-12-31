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

    const build_id_tool = b.addExecutable(.{
        .name = "build_id",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/build_id.zig"), .target = b.graph.host }),
    });
    const build_id_run = b.addRunArtifact(build_id_tool);
    const build_id_file = build_id_run.addOutputFileArg("build_id.zig");
    _ = build_id_run.addDepFileOutputArg2("build_id.d", .{});
    build_id_run.addDirectoryArg(b.path("src"));
    build_id_run.addDirectoryArg(b.path("lib"));
    build_id_run.addFileArg(b.graph.cwdRelativePath(library_path));
    crucible_mod.addImport("build_id", b.createModule(.{ .root_source_file = build_id_file }));
    crucible_mod.addObjectFile(b.graph.cwdRelativePath(library_path));

    const sdk_image_mod = b.createModule(.{
        .root_source_file = b.path("src/sdk/image.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sdk_image_mod.addImport("crucible", crucible_mod);
    const driver_mod = b.createModule(.{
        .root_source_file = b.path("src/driver/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    driver_mod.addImport("crucible", crucible_mod);
    driver_mod.addImport("sdk_image", sdk_image_mod);
    const driver = b.addExecutable(.{
        .name = "crucible",
        .root_module = driver_mod,
    });
    b.installArtifact(driver);
    b.installDirectory(.{
        .source_dir = b.path("lib/include"),
        .install_dir = .lib,
        .install_subdir = "crucible/include",
    });

    const static_capi_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    static_capi_mod.addImport("crucible", crucible_mod);
    static_capi_mod.addObjectFile(b.graph.cwdRelativePath(library_path));
    const static_library = b.addLibrary(.{
        .name = "crucible",
        .linkage = .static,
        .root_module = static_capi_mod,
    });
    static_library.installHeader(b.path("include/crucible.h"), "crucible.h");
    b.installArtifact(static_library);

    const shared_capi_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    shared_capi_mod.addImport("crucible", crucible_mod);
    shared_capi_mod.addObjectFile(b.graph.cwdRelativePath(library_path));
    const shared_library = b.addLibrary(.{
        .name = "crucible",
        .linkage = .dynamic,
        .root_module = shared_capi_mod,
    });
    shared_library.installHeader(b.path("include/crucible.h"), "crucible.h");
    b.installArtifact(shared_library);

    const arguments_mod = b.createModule(.{
        .root_source_file = b.path("src/driver/arguments.zig"),
        .target = target,
        .optimize = optimize,
    });
    arguments_mod.addImport("crucible", crucible_mod);
    const project_mod = b.createModule(.{
        .root_source_file = b.path("src/driver/project.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    project_mod.addImport("crucible", crucible_mod);
    project_mod.addImport("sdk_image", sdk_image_mod);
    project_mod.addObjectFile(b.graph.cwdRelativePath(library_path));
    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{
        "tests/lex_test.zig",
        "tests/pp_test.zig",
        "tests/parse_test.zig",
        "tests/compile_test.zig",
        "tests/arguments_test.zig",
        "tests/semantic_capsule_test.zig",
        "tests/checked_test.zig",
        "tests/attribute_test.zig",
        "tests/callconv_test.zig",
        "tests/secret_test.zig",
        "tests/debug_test.zig",
        "tests/gc_test.zig",
        "tests/cancel_query_test.zig",
        "tests/tooling_test.zig",
        "tests/lsp_test.zig",
        "tests/lsp_transport_test.zig",
        "tests/lsp_daemon_test.zig",
        "tests/query_store_test.zig",
        "tests/persistent_semantic_test.zig",
        "tests/sdk_image_test.zig",
        "tests/query_test.zig",
        "tests/extension_abi_test.zig",
        "tests/integrated_image_test.zig",
        "tests/link_conformance_test.zig",
        "tests/archive_conformance_test.zig",
        "tests/comdat_conformance_test.zig",
        "tests/tls_conformance_test.zig",
        "tests/pie_conformance_test.zig",
        "tests/tlsdesc_conformance_test.zig",
        "tests/tlsgd_conformance_test.zig",
        "tests/cleanup_test.zig",
        "tests/section_test.zig",
        "tests/array_length_test.zig",
        "tests/alias_test.zig",
        "tests/aliasing_test.zig",
        "tests/long_double_test.zig",
        "tests/vector_test.zig",
        "tests/intrinsics_test.zig",
        "tests/indeterminate_test.zig",
        "tests/condition_test.zig",
        "tests/language_test.zig",
        "tests/record_abi_test.zig",
        "tests/project_test.zig",
        "tests/replay_directive_test.zig",
        "tests/replay_embed_test.zig",
    }) |path| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        test_mod.addImport("crucible", crucible_mod);
        test_mod.addImport("arguments", arguments_mod);
        test_mod.addImport("project", project_mod);
        test_mod.addImport("sdk_image", sdk_image_mod);
        const tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const capi_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_test_mod.addIncludePath(b.path("include"));
    capi_test_mod.addObjectFile(b.graph.cwdRelativePath(library_path));
    capi_test_mod.addCSourceFile(.{
        .file = b.path("tests/capi_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra" },
    });
    capi_test_mod.linkLibrary(static_library);
    const capi_test = b.addExecutable(.{
        .name = "crucible_capi_test",
        .root_module = capi_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(capi_test).step);
}
