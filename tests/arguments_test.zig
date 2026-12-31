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
    try std.testing.expect(!arguments.verbose);
    try std.testing.expectEqual(@as(u8, 0), arguments.optimization);
    try std.testing.expectEqualStrings("unit.c", arguments.inputs.items[0]);
}

test "verbose and version options are distinct" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    for ([_][]const u8{ "-v", "--verbose" }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expect(arguments.verbose);
        try std.testing.expect(!arguments.version);
    }

    const parsed = try Arguments.parse(allocator, &.{"--version"});
    const arguments = switch (parsed) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(arguments.version);
    try std.testing.expect(!arguments.verbose);
}

test "help options are recognized" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ "-h", "--help" }) |option| {
        const parsed = try Arguments.parse(arena.allocator(), &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expect(arguments.help);
    }
}

test "job count options accept only positive integers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    for ([_][]const u8{ "-j4", "--jobs=4", "-j", "--jobs" }) |option| {
        const parsed = if (std.mem.eql(u8, option, "-j") or std.mem.eql(u8, option, "--jobs")) blk: {
            const next = if (std.mem.eql(u8, option, "-j")) "-j" else "--jobs";
            break :blk try Arguments.parse(allocator, &.{ next, "4" });
        } else try Arguments.parse(allocator, &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expectEqual(@as(?usize, 4), arguments.jobs);
    }

    for ([_][]const u8{ "-j0", "--jobs=0", "-j=2", "--jobs=bad" }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        try std.testing.expect(parsed == .failed);
    }
}

test "cache flags default on and can be disabled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const enabled = switch (try Arguments.parse(arena.allocator(), &.{"-c"})) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(enabled.lexical_cache);
    try std.testing.expect(enabled.capsule_cache);
    try std.testing.expect(enabled.semantic_cache);

    try std.testing.expect(!enabled.verify_capsules);

    const disabled = switch (try Arguments.parse(arena.allocator(), &.{ "--no-lexical-cache", "--no-capsule-cache" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(!disabled.lexical_cache);
    try std.testing.expect(!disabled.capsule_cache);
    try std.testing.expect(disabled.semantic_cache);

    const no_semantic = switch (try Arguments.parse(arena.allocator(), &.{ "--no-semantic-cache", "-c" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(!no_semantic.semantic_cache);

    const verified = switch (try Arguments.parse(arena.allocator(), &.{ "--verify-capsules", "-c" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(verified.verify_capsules);

    for ([_][]const u8{ "--capsule-cache=dir", "--capsule-cache" }) |option| {
        const parsed = if (std.mem.eql(u8, option, "--capsule-cache"))
            try Arguments.parse(arena.allocator(), &.{ "--capsule-cache", "dir" })
        else
            try Arguments.parse(arena.allocator(), &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expectEqualStrings("dir", arguments.capsule_cache_dir.?);
    }
    for ([_][]const u8{ "--sdk-image=img", "--sdk-image" }) |option| {
        const parsed = if (std.mem.eql(u8, option, "--sdk-image"))
            try Arguments.parse(arena.allocator(), &.{ "--sdk-image", "img" })
        else
            try Arguments.parse(arena.allocator(), &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expectEqualStrings("img", arguments.sdk_image.?);
    }
    for ([_][]const u8{ "--semantic-cache-dir=sem", "--semantic-cache-dir" }) |option| {
        const parsed = if (std.mem.eql(u8, option, "--semantic-cache-dir"))
            try Arguments.parse(arena.allocator(), &.{ "--semantic-cache-dir", "sem" })
        else
            try Arguments.parse(arena.allocator(), &.{option});
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expectEqualStrings("sem", arguments.semantic_cache_dir.?);
    }
}

test "checked overflow option is explicit and capability checked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const checked = switch (try Arguments.parse(allocator, &.{ "-fcheck=overflow", "-c" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(checked.check_overflow);
    try std.testing.expect(!checked.check_bounds);
    try std.testing.expect(!checked.check_null);
    const all = switch (try Arguments.parse(allocator, &.{ "-fcheck=overflow,bounds,null", "-c" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(all.check_overflow);
    try std.testing.expect(all.check_bounds);
    try std.testing.expect(all.check_null);
    const plain = switch (try Arguments.parse(allocator, &.{ "-fcheck=none", "-c" })) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(!plain.check_overflow);
    try std.testing.expect(!plain.check_bounds);
    try std.testing.expect(!plain.check_null);
    for ([_][]const u8{ "-fcheck=unknown", "-fcheck=overflow,bad" }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        switch (parsed) {
            .parsed => return error.UnexpectedParseSuccess,
            .failed => |failure| {
                try std.testing.expectEqualStrings(option, failure.option);
                try std.testing.expectEqual(.unsupported, failure.reason);
            },
        }
    }
    for ([_][]const u8{ "-fcheck=", "-fcheck=overflow," }) |option| {
        const parsed = try Arguments.parse(allocator, &.{option});
        switch (parsed) {
            .parsed => return error.UnexpectedParseSuccess,
            .failed => |failure| try std.testing.expectEqual(.invalid_value, failure.reason),
        }
    }
    const missing = try Arguments.parse(allocator, &.{"-fcheck"});
    switch (missing) {
        .parsed => return error.UnexpectedParseSuccess,
        .failed => |failure| try std.testing.expectEqual(.missing_value, failure.reason),
    }
}

test "unsupported semantic and target options fail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{
        "-ftrapv",
        "-mavx512f",
        "-mabi=lp64",
        "-fvisibility-inlines-hidden",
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

test "AVX2 is selected by the last option naming it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { options: []const []const u8, avx2: ?bool, avx: bool };
    for ([_]Case{
        .{ .options = &.{ "-mavx2", "-mno-avx2" }, .avx2 = false, .avx = false },
        .{ .options = &.{ "-mno-avx2", "-mavx2" }, .avx2 = true, .avx = false },
        .{ .options = &.{ "-mavx", "-mtune=native", "-msse4.1" }, .avx2 = null, .avx = true },
        .{ .options = &.{ "-mavx", "-mno-avx" }, .avx2 = false, .avx = false },
    }) |case| {
        const parsed = (try Arguments.parse(arena.allocator(), case.options)).parsed;
        try std.testing.expectEqual(case.avx2, parsed.avx2);
        try std.testing.expectEqual(case.avx, parsed.avx);
    }
}

test "malformed optimization levels fail instead of selecting O2" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "-Ofoo", "-O4", "-O2x", "-Osize" }) |option| {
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

test "a header is a source only when preprocessing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const preprocessed = try Arguments.parse(allocator, &.{ "api.h", "-E", "unit.i" });
    try std.testing.expectEqual(@as(usize, 2), preprocessed.parsed.inputs.items.len);
    try std.testing.expectEqual(@as(usize, 0), preprocessed.parsed.linker.items.len);

    const compiled = try Arguments.parse(allocator, &.{ "-c", "api.h", "unit.c" });
    try std.testing.expectEqual(@as(usize, 1), compiled.parsed.inputs.items.len);
}

test "the standard is kept for the system compiler and `-pedantic` is advisory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cases = [_][2][]const u8{
        .{ "-std=c99", "-std=c99" },
        .{ "-std=gnu11", "-std=gnu11" },
        .{ "-ansi", "-std=c90" },
    };

    for (cases) |case| {
        const parsed = try Arguments.parse(allocator, &.{ case[0], "-pedantic", "unit.c" });
        const arguments = switch (parsed) {
            .parsed => |value| value,
            .failed => return error.UnexpectedParseFailure,
        };
        try std.testing.expectEqualStrings(case[1], arguments.standard.?);
    }
}

test "size levels, warning promotion and default visibility" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try Arguments.parse(allocator, &.{
        "-Os",
        "-Werror",
        "-Werror=deprecated-declarations",
        "-fvisibility=hidden",
        "unit.c",
    });
    const arguments = switch (parsed) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };

    try std.testing.expectEqual(2, arguments.optimization);
    try std.testing.expect(arguments.optimize_size);
    try std.testing.expect(std.mem.indexOf(u8, arguments.optimizationPredefines(), "__OPTIMIZE_SIZE__") != null);
    try std.testing.expect(arguments.warnings_are_errors);
    try std.testing.expectEqual(.hidden, arguments.visibility);
}

test "the last frame pointer option wins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try Arguments.parse(arena.allocator(), &.{ "-fomit-frame-pointer", "-fno-omit-frame-pointer", "-fno-common", "unit.c" });
    const arguments = switch (parsed) {
        .parsed => |value| value,
        .failed => return error.UnexpectedParseFailure,
    };
    try std.testing.expect(arguments.keep_frame_pointer);
}

fn accepted(arena: std.mem.Allocator, argv: []const []const u8) !Arguments {
    return switch (try Arguments.parse(arena, argv)) {
        .parsed => |value| value,
        .failed => error.UnexpectedParseFailure,
    };
}

test "options that only tune optimizations are accepted" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    _ = try accepted(arena_state.allocator(), &.{ "-fno-inline", "-fno-math-errno", "-fno-trapping-math", "-funroll-loops", "unit.c" });
}

test "hardening is on until a flag turns it off" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const untouched = try accepted(arena, &.{"unit.c"});
    try std.testing.expect(untouched.stack_protector and untouched.cet);
    const off = try accepted(arena, &.{ "-fno-stack-protector", "-fcf-protection=none", "unit.c" });
    try std.testing.expect(!off.stack_protector and !off.cet);
    const restored = try accepted(arena, &.{ "-fno-stack-protector", "-fstack-protector-strong", "-fcf-protection=none", "-fcf-protection", "unit.c" });
    try std.testing.expect(restored.stack_protector and restored.cet);
}
