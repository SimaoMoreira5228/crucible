const std = @import("std");
const Arguments = @import("arguments").Arguments;

test "known options parse and warning options stay advisory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try Arguments.parse(allocator, &.{ "-c", "-O0", "-Wall", "-pipe", "unit.c" });
    const arguments = switch (parsed) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };

    try std.testing.expect(arguments.compile_only);
    try std.testing.expectEqual(@as(u8, 0), arguments.optimization);
    try std.testing.expectEqualStrings("unit.c", arguments.inputs.items[0]);
}

test "unsupported semantic and target options fail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{
        "-fwrapv",
        "-march=native",
        "-mabi=lp64",
        "-std=c11",
        "-Werror",
        "-Werror=unused-parameter",
        "-Wno-error",
    }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        switch (parsed) {
            .parsed => return error.UnexpectedParseSuccess,
            .failed => |failure| {
                try std.testing.expectEqualStrings(option, failure.option);
                try std.testing.expectEqual(.unsupported, failure.reason);
            },
        }
    }
}

test "malformed optimization levels fail instead of selecting O2" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "-Ofoo", "-O4", "-O2x", "-Os" }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        switch (parsed) {
            .parsed => return error.UnexpectedParseSuccess,
            .failed => |failure| {
                try std.testing.expectEqualStrings(option, failure.option);
                try std.testing.expectEqual(.invalid_value, failure.reason);
            },
        }
    }
}
