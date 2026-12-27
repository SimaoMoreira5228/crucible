const std = @import("std");
const fixtures = @import("replay_fixture.zig");

const Fixture = fixtures.Fixture;
const expectContains = fixtures.expectContains;

test "null directives before an include guard" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/guard.h",
        \\#
        \\  # /* still nothing */
        \\#
        \\#ifndef GUARD_H
        \\#define GUARD_H
        \\int guarded = __LINE__;
        \\#
        \\if (0) {}
        \\#
        \\endif
        \\#endif
        \\#
        \\
    );
    try fixture.expectGccAgrees(
        \\#include <guard.h>
        \\#include <guard.h>
        \\
    );
    try std.testing.expect(fixture.capsules.stats().hits > 0);
}

test "a null directive does not join the next line into a guard" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/unguarded.h",
        \\#
        \\ifndef Z
        \\int z;
        \\#endif
        \\
    );
    const source =
        \\#define Z
        \\#include <unguarded.h>
        \\
    ;
    try expectContains(try fixture.observe(source), "#endif without #if");
    try fixture.expectGccAgrees(source);
}

test "directives with side effects around closing declarations" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/closing.h",
        \\struct at_brace {
        \\  char c;
        \\  int i;
        \\#define TAIL 4
        \\#pragma pack(1)
        \\}
        \\#undef TAIL
        \\;
        \\#pragma pack()
        \\struct inside {
        \\  char c;
        \\#pragma pack(1)
        \\  int i;
        \\#pragma pack()
        \\};
        \\int sizes = sizeof(struct at_brace) * 10 + sizeof(struct inside)
        \\#define END 7
        \\;
        \\_Static_assert(sizeof(struct at_brace) == 5, "packed at the brace");
        \\_Static_assert(sizeof(struct inside) == 8, "not packed at the brace");
        \\#ifndef LATE
        \\int early = END;
        \\#endif
        \\
    );
    const source =
        \\#include <closing.h>
        \\#ifdef TAIL
        \\#error "TAIL is still defined"
        \\#endif
        \\int end = END;
        \\
    ;
    try fixture.expectGccAgrees(source);
    try fixture.expectGccDiagnoses(source);
    try std.testing.expect(std.mem.find(u8, try fixture.compile(source, .{ .directories = &fixture.directories }, null), "error ") == null);
}

test "replayed writes around closing declarations" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/tail.h",
        \\struct tail {
        \\  int i;
        \\#define INSIDE 3
        \\}
        \\#undef INSIDE
        \\#define BETWEEN 4
        \\;
        \\int last = BETWEEN
        \\#define AFTER 5
        \\
    );
    try fixture.expectGccAgrees(
        \\#include <tail.h>
        \\;
        \\#ifdef INSIDE
        \\#error "INSIDE is still defined"
        \\#endif
        \\int after = AFTER + BETWEEN;
        \\
    );
    try std.testing.expect(fixture.capsules.stats().hits > 0);
    try std.testing.expect(fixture.semantic.stats().hits > 0);
}

test "a macro invocation does not reach past the end of its file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/name.h",
        \\#define CALL(x) x
        \\int a = CALL
        \\
    );
    try fixture.write("first/open.h",
        \\int b = CALL(
        \\
    );
    try fixture.expectGccAgrees(
        \\#include <name.h>
        \\(1);
        \\
    );

    const unterminated =
        \\#define CALL(x) x
        \\#include <open.h>
        \\1);
        \\
    ;
    try expectContains(try fixture.observe(unterminated), "unterminated macro invocation");
    try fixture.expectGccAgrees(unterminated);
}

test "poisoned names in directives and macro arguments" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const refused = [_][]const u8{
        "#pragma GCC poison bad\nint bad;\n",
        "#pragma GCC poison bad\n#define DROP(x) 0\nint y = DROP(bad);\n",
        "#pragma GCC poison bad\n#ifdef bad\n#endif\n",
        "#pragma GCC poison bad\n#if defined(bad)\n#endif\n",
        "#pragma GCC poison bad\n#define Q bad\n",
        "#pragma GCC poison bad\n#undef bad\n",
        "#pragma GCC poison bad\n#pragma weak bad\n",
        "_Pragma(\"GCC poison bad\")\nint bad;\n",
    };
    for (refused) |source| {
        try expectContains(try fixture.observe(source), "attempt to use poisoned \"bad\"");
        try fixture.expectGccAgrees(source);
    }

    const accepted = [_][]const u8{
        "#define OLD bad\n#pragma GCC poison bad\nint OLD;\n",
        "#pragma GCC poison bad\n#if 0\nint bad;\n#endif\nint good;\n",
        "#pragma GCC poison bad\n#if 0\n#elif defined(bad)\n#endif\nint good;\n",
        "#pragma GCC poison bad\n#pragma GCC poison bad worse\nint good;\n",
    };
    for (accepted) |source| try fixture.expectGccAgrees(source);
}

test "a name poisoned after a header was recorded is refused on replay" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/uses.h", "int bad;\n");
    try fixture.expectGccAgrees("#include <uses.h>\n");

    const source = "#pragma GCC poison bad\n#include <uses.h>\n";
    try expectContains(try fixture.observe(source), "first/uses.h:1: attempt to use poisoned");
    try fixture.expectGccAgrees(source);
}

test "pragma messages and their locations" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/notes.h",
        \\#define SUFFIX " world"
        \\#pragma message("hello" SUFFIX)
        \\_Pragma("message \"from an operator\"")
        \\#define NOTE _Pragma("message \"from a macro\"")
        \\
        \\NOTE
        \\#line 40 "renamed.h"
        \\#pragma message "renumbered"
        \\#pragma GCC warning "asked for"
        \\#warning also asked for
        \\int line = __LINE__;
        \\#if __LINE__ != 44
        \\#error "wrong line"
        \\#endif
        \\
    );
    const source =
        \\#include <notes.h>
        \\#pragma message("after")
        \\NOTE
        \\
    ;
    const observed = try fixture.observe(source);
    try expectContains(observed, "first/notes.h:2: #pragma message: hello world");
    try expectContains(observed, "first/notes.h:6: #pragma message: from a macro");
    try expectContains(observed, "renamed.h:40: #pragma message: renumbered");
    try expectContains(observed, "main.c:3: #pragma message: from a macro");
    try fixture.expectGccDiagnoses(source);
    try fixture.expectGccAgrees(source);

    const failing =
        \\
        \\_Pragma("GCC error \"refused\"")
        \\
    ;
    try expectContains(try fixture.observe(failing), "main.c:2: refused");
    try fixture.expectGccDiagnoses(failing);
}

test "a pragma from a header is reported in that header" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/directive.h", "\n#pragma pack(3)\n");
    try fixture.write("first/operator.h", "\n\n_Pragma(\"pack(3)\")\n");
    const options = @import("crucible").Options{ .directories = &fixture.directories };
    try expectContains(
        try fixture.compile("#include <directive.h>\n", options, null),
        "first/directive.h:2: unsupported #pragma pack",
    );
    try expectContains(
        try fixture.compile("#include <operator.h>\n", options, null),
        "first/operator.h:3: unsupported #pragma pack",
    );
}

test "_Pragma acts as the directive it spells" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("first/once.h", "_Pragma(\"once\")\nint only;\n");
    try fixture.expectGccAgrees(
        \\#include <once.h>
        \\#include <once.h>
        \\#define M 1
        \\_Pragma("push_macro(\"M\")")
        \\#undef M
        \\#define M 2
        \\int two = M;
        \\_Pragma("pop_macro(\"M\")")
        \\int one = M;
        \\
    );
}
