const std = @import("std");
const builtin = @import("builtin");
const crucible = @import("crucible");

const gpa = std.testing.allocator;

const vm_pragma =
    "#pragma ingot callconv vm x86_64 args(r12, r13) fp_args(xmm2) returns(rax, xmm0) preserved(none) stack(align 16, no_red_zone)\n";

fn requireX86() !void {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
}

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

fn compileIr(source: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "callconv.c",
        source,
        .{},
        .{ .emit = .ir },
    );
    return gpa.dupe(u8, try expectObject(result));
}

test "custom conventions lower functions, calls, and function pointers" {
    try requireX86();
    const source = vm_pragma ++
        "#pragma ingot callconv vm_c x86_64 args(rax, rcx) returns(rax) preserved(none) stack(align 16, no_red_zone)\n" ++
        \\long add_vm(long a, long b) [[ingot::callconv(vm)]] { return a + b; }
        \\long call_vm(long a, long b) { return add_vm(a, b); }
        \\double scale_vm(double x, long k) [[ingot::callconv(vm)]] { return x * k; }
        \\double call_scale(double x, long k) { return scale_vm(x, k); }
        \\typedef long (*vm_fn)(long, long) [[ingot::callconv(vm)]];
        \\long call_indirect(vm_fn fn, long a, long b) { return fn(a, b); }
        \\long local_pointer(long a, long b) {
        \\    long (*fn)(long, long) [[ingot::callconv(vm)]] = add_vm;
        \\    return fn(a, b);
        \\}
        \\long add_vm_c(long a, long b) [[ingot::callconv(vm_c)]] { return a - b; }
        \\long cross_tail(long x) { [[ingot::tail]] return add_vm_c(x, 1); }
    ;
    const ir = try compileIr(source);
    defer gpa.free(ir);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func callconv @vm @add_vm") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 callconv @vm @add_vm") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "func callconv @vm @scale_vm") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.f64 callconv @vm @scale_vm") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 callconv @vm %0") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 callconv @vm %2") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir, "call.i64 callconv @vm_c tail @add_vm_c") != null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const object = try crucible.compile(
        gpa,
        arena.allocator(),
        std.testing.io,
        "callconv.c",
        source,
        .{},
        .{},
    );
    const bytes = try expectObject(object);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x7fELF"));
}

test "custom conventions execute through the JIT" {
    try requireX86();
    const pragma =
        "#pragma ingot callconv vm x86_64 args(r12, r13) fp_args(xmm2) returns(rax, xmm0) preserved(none) stack(align 16, no_red_zone)\n";
    const cross_pragma =
        "#pragma ingot callconv vm_c x86_64 args(rax, rcx) returns(rax) preserved(none)\n";
    const source = pragma ++ cross_pragma ++
        \\long add_vm(long a, long b) [[ingot::callconv(vm)]] { return a - b; }
        \\long call_vm(long a, long b) { return add_vm(a, b); }
        \\double scale_vm(double x, long k) [[ingot::callconv(vm)]] { return x * k; }
        \\double run_scale(double x, long k) { return scale_vm(x, k); }
        \\typedef long (*vm_fn)(long, long) [[ingot::callconv(vm)]];
        \\long call_indirect(vm_fn fn, long a, long b) { return fn(a, b); }
        \\long sum_vm(long n, long acc) [[ingot::callconv(vm)]] {
        \\    if (n == 0) return acc;
        \\    [[ingot::tail]] return sum_vm(n - 1, acc + n);
        \\}
        \\long run_tail(long n) { return sum_vm(n, 0); }
        \\long c_helper(long x) { return x * 3; }
        \\long add_vm_c(long a, long b) [[ingot::callconv(vm_c)]] { return a + b; }
        \\long tail_to_vm(long x) { [[ingot::tail]] return add_vm_c(x, 1); }
        \\long tail_from_vm(long x) [[ingot::callconv(vm)]] { [[ingot::tail]] return c_helper(x); }
        \\long run_tail_to_vm(long x) { return tail_to_vm(x); }
        \\long run_tail_from_vm(long x) { return tail_from_vm(x); }
    ;
    for ([_]u8{ 0, 2 }) |optimization| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compileJit(
            gpa,
            arena.allocator(),
            std.testing.io,
            "callconv_jit.c",
            source,
            .{},
            .{ .optimization = optimization },
        );
        const jit = switch (result) {
            .jit => |handle| handle,
            .failed => |diagnostic| {
                std.debug.print("jit failed: {s}\n", .{diagnostic.message});
                return error.TestUnexpectedResult;
            },
        };
        defer jit.deinit();
        const call_vm_symbol = jit.lookup("call_vm") orelse return error.TestUnexpectedResult;
        const call_vm: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(call_vm_symbol));
        try std.testing.expectEqual(@as(i64, -2), call_vm(20, 22));
        const add_vm_address = jit.lookup("add_vm") orelse return error.TestUnexpectedResult;
        const call_indirect_symbol = jit.lookup("call_indirect") orelse return error.TestUnexpectedResult;
        const call_indirect: *const fn (?*anyopaque, i64, i64) callconv(.c) i64 =
            @ptrCast(@alignCast(call_indirect_symbol));
        try std.testing.expectEqual(@as(i64, -2), call_indirect(add_vm_address, 20, 22));
        const run_scale_symbol = jit.lookup("run_scale") orelse return error.TestUnexpectedResult;
        const run_scale: *const fn (f64, i64) callconv(.c) f64 = @ptrCast(@alignCast(run_scale_symbol));
        try std.testing.expectEqual(@as(f64, 10.0), run_scale(2.5, 4));
        const run_tail_symbol = jit.lookup("run_tail") orelse return error.TestUnexpectedResult;
        const run_tail: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(run_tail_symbol));
        try std.testing.expectEqual(@as(i64, 5050), run_tail(100));
        const to_symbol = jit.lookup("run_tail_to_vm") orelse return error.TestUnexpectedResult;
        const run_to: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(to_symbol));
        try std.testing.expectEqual(@as(i64, 42), run_to(41));
        const from_symbol = jit.lookup("run_tail_from_vm") orelse return error.TestUnexpectedResult;
        const run_from: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(from_symbol));
        try std.testing.expectEqual(@as(i64, 42), run_from(14));
    }
}

test "custom convention pragmas and attributes produce conservative diagnostics" {
    try requireX86();
    const small_pragma =
        "#pragma ingot callconv small x86_64 args(r12) returns(rax) preserved(none)\n";
    const fp_pragma =
        "#pragma ingot callconv fp x86_64 args(r12) returns(xmm0) preserved(none)\n";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "#pragma ingot unknown\nint f(void);\n", "unsupported ingot pragma" },
        .{ "#pragma ingot callconv vm\n", "expected a target architecture" },
        .{ "#pragma ingot callconv vm args(r12)\n", "unknown callconv target architecture" },
        .{ "#pragma ingot callconv vm mips\n", "unknown callconv target architecture" },
        .{ "#pragma ingot callconv fast x86_64 args(r12)\n", "callconv name is reserved" },
        .{ "#pragma ingot callconv vm x86_64 args(r12) bogus(x)\n", "unsupported callconv option bogus" },
        .{ "#pragma ingot callconv vm x86_64 args(r12) args(r13)\n", "duplicate args option" },
        .{ "#pragma ingot callconv vm x86_64 args(rsp)\n", "invalid callconv vm for x86_64" },
        .{ "#pragma ingot callconv vm x86_64 args(r12) stack(align 3)\n", "stack alignment must be a power of two" },
        .{ "#pragma ingot callconv vm x86_64 args(r12)\n#pragma ingot callconv vm x86_64 args(r13)\n", "conflicting redefinition of callconv vm for x86_64" },
        .{ "#pragma ingot callconv vm x86_64 args(r12) returns(rax) preserved(rax)\n", "preserves one of its return registers" },
        .{ vm_pragma ++ "long f(long) [[ingot::callconv(missing)]];\n", "calling convention missing is not declared for x86_64" },
        .{ vm_pragma ++ "int value [[ingot::callconv(vm)]];\n", "ingot::callconv applies only to functions or function pointers" },
        .{ vm_pragma ++ "long f(long) [[ingot::callconv(vm)]] __attribute__((preserve_none));\n", "conflicting calling convention attributes" },
        .{ vm_pragma ++ "long f(long);\nlong f(long x) [[ingot::callconv(vm)]] { return x; }\n", "conflicting calling conventions" },
        .{ vm_pragma ++ "long f(long, ...) [[ingot::callconv(vm)]];\n", "does not support variadic" },
        .{ small_pragma ++ "long f(long, long) [[ingot::callconv(small)]];\n", "accepts at most 1 integer arguments" },
        .{ fp_pragma ++ "double f(double) [[ingot::callconv(fp)]];\n", "accepts at most 0 floating arguments" },
        .{ "#pragma ingot callconv nr x86_64 args(r12) preserved(none)\nlong f(long) [[ingot::callconv(nr)]];\n", "has no integer return register" },
        .{ "#pragma ingot callconv nfr x86_64 args(r12) returns(rax) preserved(none)\ndouble f(long) [[ingot::callconv(nfr)]];\n", "has no floating return register" },
        .{ vm_pragma ++ "struct s { long x; };\nlong f(struct s x) [[ingot::callconv(vm)]];\n", "requires scalar or pointer parameters" },
        .{ vm_pragma ++ "struct s { long x; };\nstruct s f(long x) [[ingot::callconv(vm)]];\n", "requires a scalar or void result" },
        .{ vm_pragma ++ "__int128 f(long x) [[ingot::callconv(vm)]];\n", "requires a supported scalar result width" },
        .{ vm_pragma ++ "long f(__int128 x) [[ingot::callconv(vm)]];\n", "requires supported scalar argument widths" },
        .{ "#pragma ingot callconv arm aarch64 args(x19) returns(x0) preserved(none)\nlong f(long x) [[ingot::callconv(arm)]];\n", "calling convention arm is not declared for x86_64" },
        .{ vm_pragma ++ "long f(long) [[ingot::callconv()]];\n", "expected a calling convention name in ingot::callconv" },
        .{ vm_pragma ++ "long g(long) __attribute__((preserve_none));\nlong f(long x) [[ingot::callconv(vm)]] { [[ingot::tail]] return g(x); }\n", "musttail call convention must match" },
        .{ vm_pragma ++ "long add_vm(long, long) [[ingot::callconv(vm)]];\nlong f(long x) { [[ingot::tail]] return add_vm(x, 1); }\n", "musttail call arguments use registers preserved by the calling convention" },
        .{ "#pragma ingot callconv rdx_ret x86_64 args(rax, rcx) returns(rdx) preserved(none)\nlong add_rdx(long, long) [[ingot::callconv(rdx_ret)]];\nlong f(long x) { [[ingot::tail]] return add_rdx(x, 1); }\n", "musttail custom call result register must match the enclosing function" },
    };
    for (cases) |entry| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "bad_callconv.c",
            entry[0],
            .{},
            .{ .emit = .ir },
        );
        switch (result) {
            .object => return error.TestUnexpectedResult,
            .failed => |diagnostic| {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, entry[1]) != null);
            },
        }
    }
}

test "persistent semantic cache preserves custom convention notes" {
    try requireX86();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "callconv.h",
        .data =
        \\static inline long cached_op(long a, long b) [[ingot::callconv(vm)]] {
        \\    return a - b;
        \\}
        ,
    });
    var path_arena: std.heap.ArenaAllocator = .init(gpa);
    defer path_arena.deinit();
    const root = try std.fmt.allocPrint(path_arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_dir = try std.fs.path.join(path_arena.allocator(), &.{ root, "semantic" });
    const directories = [_][]const u8{root};
    const options = crucible.Options{ .directories = &directories };
    const source = vm_pragma ++ "#include <callconv.h>\nlong entry(long a, long b) { return cached_op(a, b); }\n";

    {
        var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
        defer cache.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const first = try crucible.compile(
            gpa,
            arena.allocator(),
            std.testing.io,
            "callconv_cache.c",
            source,
            options,
            .{ .emit = .ir, .semantic_cache = &cache },
        );
        const first_ir = try expectObject(first);
        try std.testing.expect(std.mem.indexOf(u8, first_ir, "func callconv @vm @cached_op") != null);
    }

    var clean_arena: std.heap.ArenaAllocator = .init(gpa);
    defer clean_arena.deinit();
    const clean = try crucible.compile(
        gpa,
        clean_arena.allocator(),
        std.testing.io,
        "callconv_cache.c",
        source,
        options,
        .{ .emit = .ir },
    );
    const clean_ir = try expectObject(clean);

    var cache = try crucible.SemanticCache.initPersistent(gpa, std.testing.io, cache_dir);
    defer cache.deinit();
    var verified_arena: std.heap.ArenaAllocator = .init(gpa);
    defer verified_arena.deinit();
    const verified = try crucible.compile(
        gpa,
        verified_arena.allocator(),
        std.testing.io,
        "callconv_cache.c",
        source,
        options,
        .{ .emit = .ir, .semantic_cache = &cache, .verify_capsules = true },
    );
    const verified_ir = try expectObject(verified);
    try std.testing.expectEqualStrings(clean_ir, verified_ir);
    try std.testing.expect(std.mem.indexOf(u8, verified_ir, "func callconv @vm @cached_op") != null);
    try std.testing.expect(cache.stats().hits > 0);
}
