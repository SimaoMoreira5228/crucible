const std = @import("std");
const fixtures = @import("replay_fixture.zig");

const Fixture = fixtures.Fixture;
const expectContains = fixtures.expectContains;

const nested =
    \\#include <outer.h>
    \\
;

fn writeHeaders(fixture: *Fixture, resource: []const u8) !void {
    try fixture.write("first/outer.h", "int before;\n#include <inner.h>\nint after;\n");
    var buffer: [128]u8 = undefined;
    const inner = try std.fmt.bufPrint(&buffer, "const unsigned char data[] = {{\n#embed {s}\n}};\n", .{resource});
    try fixture.write("first/inner.h", inner);
}

test "embedded content changes and disappears" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try writeHeaders(&fixture, "<blob.bin>");
    try fixture.write("second/blob.bin", "AB");
    try fixture.expectGccAgrees(nested);

    try fixture.write("second/blob.bin", "CD");
    try expectContains(try fixture.observe(nested), "67 @");
    try fixture.expectGccAgrees(nested);

    try fixture.remove("second/blob.bin");
    try expectContains(try fixture.observe(nested), "resource not found");
    try fixture.expectGccAgrees(nested);

    try fixture.write("second/blob.bin", "E");
    try fixture.expectGccAgrees(nested);
}

test "a resource found earlier in the search shadows the one embedded before" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try writeHeaders(&fixture, "<blob.bin>");
    try fixture.write("second/blob.bin", "A");
    try fixture.expectGccAgrees(nested);

    try fixture.write("first/blob.bin", "B");
    try expectContains(try fixture.observe(nested), "66 @");
    try fixture.expectGccAgrees(nested);

    try writeHeaders(&fixture, "\"quoted.bin\"");
    try fixture.write("quote/quoted.bin", "A");
    try fixture.expectGccAgrees(nested);
    try fixture.write("first/quoted.bin", "B");
    try expectContains(try fixture.observe(nested), "66 @");
    try fixture.expectGccAgrees(nested);
}

test "__has_embed follows the resource" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/has.h",
        \\#if __has_embed(<has.bin>) == __STDC_EMBED_FOUND__
        \\int found;
        \\#elif __has_embed(<has.bin>) == __STDC_EMBED_EMPTY__
        \\int empty;
        \\#else
        \\int missing;
        \\#endif
        \\#ifdef __has_embed
        \\int known;
        \\#endif
        \\
    );
    const source =
        \\#define __STDC_EMBED_NOT_FOUND__ 0
        \\#define __STDC_EMBED_FOUND__ 1
        \\#define __STDC_EMBED_EMPTY__ 2
        \\#include <has.h>
        \\
    ;
    // NOTE: unlike GCC, the resource is listed as a dependency, as `__has_include` headers are.
    try expectContains(try fixture.observe(source), "missing @");
    try fixture.write("second/has.bin", "x");
    try expectContains(try fixture.observe(source), "found @");
    try fixture.write("first/has.bin", "");
    try expectContains(try fixture.observe(source), "empty @");
    try fixture.write("first/has.bin", "y");
    try expectContains(try fixture.observe(source), "found @");
    try fixture.remove("first/has.bin");
    try fixture.remove("second/has.bin");
    try expectContains(try fixture.observe(source), "missing @");
}

test "embed parameters that are not supported are refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/blob.bin", "AB");
    try expectContains(
        try fixture.observe("int a[] = {\n#embed <blob.bin> gnu::offset(1)\n};\n"),
        "main.c:2: unsupported #embed parameter",
    );
    try expectContains(
        try fixture.observe("#if __has_embed(<blob.bin> gnu::offset(1))\nint a;\n#else\nint b;\n#endif\n"),
        "b @",
    );
}
