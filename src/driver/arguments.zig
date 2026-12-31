const std = @import("std");
const crucible = @import("crucible");

pub const Dependencies = enum {
    none,
    // NOTE: `-M` writes the rule in place of compiling.
    instead,
    // NOTE: `-MD` writes it on the side.
    beside,
};

pub const ParseFailure = struct {
    option: []const u8,
    reason: enum { missing_value, invalid_value, unsupported },
};

pub const ParseResult = union(enum) {
    parsed: Arguments,
    failed: ParseFailure,
};

// NOTE: these only let the compiler use more instructions, so baseline code still honors them.
// NOTE: these only allow or tune optimizations, so leaving them unused changes no behaviour.
const unused_options = [_][]const u8{
    "-msse",              "-msse2",           "-msse3",              "-fno-inline",
    "-fno-math-errno",    "-funroll-loops",   "-fmodulo-sched",      "-fmodulo-sched-allow-regmoves",
    "-fno-trapping-math", "-ftree-vectorize", "-fno-tree-vectorize",
};

pub const Arguments = struct {
    inputs: std.ArrayList([]const u8) = .empty,
    // NOTE: objects, archives and libraries, handed to the linker in order.
    linker: std.ArrayList([]const u8) = .empty,
    include_directories: std.ArrayList([]const u8) = .empty,
    system_directories: std.ArrayList([]const u8) = .empty,
    quote_directories: std.ArrayList([]const u8) = .empty,
    // NOTE: `-D` and `-U` as source lines read before each file.
    definitions: std.ArrayList(u8) = .empty,
    output: ?[]const u8 = null,
    compile_only: bool = false,
    emit_ir: bool = false,
    optimization: u8 = 0,
    optimize_size: bool = false,
    preprocess_only: bool = false,
    standard: ?[]const u8 = null,
    dump_machine: bool = false,
    pic: bool = false,
    keep_frame_pointer: bool = false,
    stack_protector: bool = true,
    cet: bool = true,
    debug: bool = false,
    codegen_report: ?[]const u8 = null,
    check_overflow: bool = false,
    wrap_signed: bool = false,
    strict_aliasing: bool = true,
    // NOTE: null until an option names a level, so that `-march` can decide.
    sse: ?crucible.SseLevel = null,
    check_bounds: bool = false,
    check_null: bool = false,
    visibility: crucible.Visibility = .default,
    warnings_are_errors: bool = false,
    version: bool = false,
    verbose: bool = false,
    help: bool = false,
    lexical_cache: bool = true,
    capsule_cache: bool = true,
    capsule_cache_dir: ?[]const u8 = null,
    semantic_cache: bool = true,
    semantic_cache_dir: ?[]const u8 = null,
    sdk_image: ?[]const u8 = null,
    verify_capsules: bool = false,
    jobs: ?usize = null,
    avx2: ?bool = null,
    avx: bool = false,
    march: ?[]const u8 = null,
    dependencies: Dependencies = .none,
    // NOTE: whether the rule names system headers, which `-MM` and `-MMD` leave out.
    system_dependencies: bool = true,
    dependency_file: ?[]const u8 = null,
    dependency_target: ?[]const u8 = null,
    phony_dependencies: bool = false,

    fn oneOf(argument: []const u8, names: []const []const u8) bool {
        for (names) |name| {
            if (std.mem.eql(u8, argument, name)) return true;
        }
        return false;
    }

    // NOTE: a header is a source only when nothing is to be compiled from it.
    fn takeHeaders(self: *Arguments, arena: std.mem.Allocator) !void {
        var kept: usize = 0;
        for (self.linker.items) |argument| {
            if (argument.len > 0 and argument[0] != '-' and std.mem.endsWith(u8, argument, ".h")) {
                try self.inputs.append(arena, argument);
                continue;
            }
            self.linker.items[kept] = argument;
            kept += 1;
        }
        self.linker.shrinkRetainingCapacity(kept);
    }

    // NOTE: the options that are whole words. Returns false for the ones that take their letter apart.
    fn word(self: *Arguments, arena: std.mem.Allocator, argument: []const u8) !bool {
        if (std.mem.eql(u8, argument, "--emit-ir")) {
            self.emit_ir = true;
            self.compile_only = true;
        } else if (oneOf(argument, &.{ "--help", "-h" })) {
            self.help = true;
        } else if (std.mem.eql(u8, argument, "--version")) {
            self.version = true;
        } else if (oneOf(argument, &.{ "--verbose", "-v" })) {
            self.verbose = true;
        } else if (std.mem.eql(u8, argument, "--no-lexical-cache")) {
            self.lexical_cache = false;
        } else if (std.mem.eql(u8, argument, "--no-capsule-cache")) {
            self.capsule_cache = false;
        } else if (std.mem.eql(u8, argument, "--no-semantic-cache")) {
            self.semantic_cache = false;
        } else if (std.mem.eql(u8, argument, "--verify-capsules")) {
            self.verify_capsules = true;
        } else if (oneOf(argument, &.{ "-g", "-g1", "-g2", "-g3", "-ggdb" })) {
            self.debug = true;
        } else if (std.mem.eql(u8, argument, "-g0")) {
            self.debug = false;
        } else if (oneOf(argument, &.{ "-fPIC", "-fpic", "-fPIE", "-fpie" })) {
            self.pic = true;
        } else if (std.mem.eql(u8, argument, "-fno-strict-aliasing")) {
            self.strict_aliasing = false;
        } else if (std.mem.eql(u8, argument, "-fstrict-aliasing")) {
            self.strict_aliasing = true;
        } else if (oneOf(argument, &.{ "-fwrapv", "-fno-strict-overflow" })) {
            self.wrap_signed = true;
        } else if (oneOf(argument, &.{ "-fno-wrapv", "-fstrict-overflow" })) {
            self.wrap_signed = false;
        } else if (std.mem.startsWith(u8, argument, "-fcodegen-report=")) {
            self.codegen_report = argument["-fcodegen-report=".len..];
        } else if (std.mem.eql(u8, argument, "-fno-omit-frame-pointer")) {
            self.keep_frame_pointer = true;
        } else if (std.mem.eql(u8, argument, "-fomit-frame-pointer")) {
            self.keep_frame_pointer = false;
        } else if (std.mem.eql(u8, argument, "-fno-stack-protector")) {
            self.stack_protector = false;
        } else if (oneOf(argument, &.{ "-fstack-protector", "-fstack-protector-strong" })) {
            self.stack_protector = true;
        } else if (oneOf(argument, &.{ "-fcf-protection=none", "-fcf-protection=return" })) {
            self.cet = false;
        } else if (oneOf(argument, &.{ "-fcf-protection", "-fcf-protection=full", "-fcf-protection=branch" })) {
            self.cet = true;
        } else if (oneOf(argument, &.{ "-shared", "-static", "-rdynamic", "-s", "-pie", "-no-pie", "-pthread" }) or
            std.mem.startsWith(u8, argument, "-Wl,"))
        {
            try self.linker.append(arena, argument);
        } else if (oneOf(argument, &.{ "-M", "-MM" })) {
            self.dependencies = .instead;
            self.system_dependencies = argument.len == 2;
        } else if (oneOf(argument, &.{ "-MD", "-MMD" })) {
            self.dependencies = .beside;
            self.system_dependencies = argument.len == 3;
        } else if (std.mem.eql(u8, argument, "-MP")) {
            self.phony_dependencies = true;
        } else if (std.mem.startsWith(u8, argument, "-std=")) {
            self.standard = argument;
        } else if (std.mem.eql(u8, argument, "-ansi")) {
            self.standard = "-std=c90";
        } else if (oneOf(argument, &.{ "-Werror", "-Werror=cpp" })) {
            self.warnings_are_errors = true;
        } else if (std.mem.eql(u8, argument, "-Wno-error") or
            std.mem.startsWith(u8, argument, "-Werror=") or
            std.mem.startsWith(u8, argument, "-Wno-error="))
        {
            // NOTE: a warning Crucible never raises needs nothing to promote or demote it.
            if (std.mem.eql(u8, argument, "-Wno-error")) self.warnings_are_errors = false;
        } else if (std.mem.eql(u8, argument, "-mavx2")) {
            self.avx2 = true;
        } else if (std.mem.eql(u8, argument, "-mavx")) {
            self.avx = true;
        } else if (std.mem.eql(u8, argument, "-mno-avx2")) {
            self.avx2 = false;
        } else if (std.mem.eql(u8, argument, "-mno-avx")) {
            self.avx2 = false;
            self.avx = false;
        } else if (std.mem.eql(u8, argument, "-mssse3")) {
            if (self.sse != .sse41) self.sse = .ssse3;
        } else if (oneOf(argument, &.{ "-msse4", "-msse4.1", "-msse4.2" })) {
            self.sse = .sse41;
        } else if (std.mem.eql(u8, argument, "-mno-ssse3")) {
            self.sse = .baseline;
        } else if (oneOf(argument, &.{ "-mno-sse4", "-mno-sse4.1" })) {
            if (self.sse == .sse41) self.sse = .ssse3;
        } else if (std.mem.startsWith(u8, argument, "-march=")) {
            self.march = argument;
        } else if (std.mem.startsWith(u8, argument, "-mtune=") or oneOf(argument, &unused_options)) {
            return true;
        } else if (std.mem.eql(u8, argument, "-dumpmachine")) {
            self.dump_machine = true;
        } else return false;
        return true;
    }

    // NOTE: the options whose value may be the next argument.
    fn valued(self: *Arguments, arena: std.mem.Allocator, args: []const []const u8, index: *usize) !bool {
        const names = [_][]const u8{
            "-include", "--capsule-cache", "--semantic-cache-dir", "--sdk-image",
            "-isystem", "-iquote",         "-MF",                  "-MT",
            "-MQ",      "--jobs",          "-j",                   "-x",
            "-o",       "-I",              "-D",                   "-U",
            "-l",       "-L",
        };
        const argument = args[index.*];
        const name = for (names) |candidate| {
            if (std.mem.startsWith(u8, argument, candidate)) break candidate;
        } else return false;

        var value = argument[name.len..];
        if ((std.mem.eql(u8, name, "--jobs") or std.mem.eql(u8, name, "--capsule-cache") or
            std.mem.eql(u8, name, "--semantic-cache-dir") or std.mem.eql(u8, name, "--sdk-image")) and
            value.len != 0 and value[0] == '=')
        {
            value = value[1..];
        }
        if (value.len == 0) {
            index.* += 1;
            if (index.* == args.len) return error.MissingValue;
            value = args[index.*];
        }
        if (std.mem.eql(u8, name, "-include")) {
            try self.definitions.print(arena, "#include \"{s}\"\n", .{value});
        } else if (std.mem.eql(u8, name, "-isystem")) {
            try self.system_directories.append(arena, value);
        } else if (std.mem.eql(u8, name, "-iquote")) {
            try self.quote_directories.append(arena, value);
        } else if (std.mem.eql(u8, name, "-MF")) {
            self.dependency_file = value;
        } else if (std.mem.eql(u8, name, "-MT") or std.mem.eql(u8, name, "-MQ")) {
            self.dependency_target = value;
        } else if (std.mem.eql(u8, name, "-o")) {
            self.output = value;
        } else if (std.mem.eql(u8, name, "-j") or std.mem.eql(u8, name, "--jobs")) {
            const count = std.fmt.parseInt(usize, value, 10) catch return error.InvalidValue;
            if (count == 0) return error.InvalidValue;
            self.jobs = count;
        } else if (std.mem.eql(u8, name, "--capsule-cache")) {
            self.capsule_cache_dir = value;
        } else if (std.mem.eql(u8, name, "--semantic-cache-dir")) {
            self.semantic_cache_dir = value;
        } else if (std.mem.eql(u8, name, "--sdk-image")) {
            self.sdk_image = value;
        } else if (std.mem.eql(u8, name, "-I")) {
            try self.include_directories.append(arena, value);
        } else if (std.mem.eql(u8, name, "-D")) {
            const equals = std.mem.findScalar(u8, value, '=');
            const macro = value[0 .. equals orelse value.len];
            const body = if (equals) |at| value[at + 1 ..] else "1";
            try self.definitions.print(arena, "#define {s} {s}\n", .{ macro, body });
        } else if (std.mem.eql(u8, name, "-U")) {
            try self.definitions.print(arena, "#undef {s}\n", .{value});
        } else if (std.mem.eql(u8, name, "-l") or std.mem.eql(u8, name, "-L")) {
            try self.linker.append(arena, try std.mem.concat(arena, u8, &.{ name, value }));
        }
        return true;
    }

    // NOTE: the probe runs unoptimized, and headers drop `always_inline` when they see `__NO_INLINE__`.
    // TODO: define `__OPTIMIZE__` once builtins take arguments that are only constant after inlining;
    // the system intrinsic headers pass parameters to them under it.
    pub fn optimizationPredefines(self: *const Arguments) []const u8 {
        if (self.optimization == 0) return "";
        if (self.optimize_size) return "#undef __NO_INLINE__\n#define __OPTIMIZE_SIZE__ 1\n";
        return "#undef __NO_INLINE__\n";
    }

    pub fn c89(self: *const Arguments) bool {
        const standard = self.standard orelse return false;
        const early = [_][]const u8{
            "-std=c89",
            "-std=c90",
            "-std=gnu89",
            "-std=gnu90",
            "-std=iso9899:1990",
            "-std=iso9899:199409",
        };
        for (early) |name| {
            if (std.mem.eql(u8, standard, name)) return true;
        }
        return false;
    }

    pub fn parse(arena: std.mem.Allocator, args: []const []const u8) !ParseResult {
        var result = Arguments{};
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            const argument = args[index];
            if (argument.len < 2 or argument[0] != '-') {
                const source = std.mem.endsWith(u8, argument, ".c") or std.mem.endsWith(u8, argument, ".i");
                const list = if (source) &result.inputs else &result.linker;
                try list.append(arena, argument);
                continue;
            }

            if (try result.word(arena, argument)) continue;
            const takes_value = result.valued(arena, args, &index) catch |err| {
                if (err == error.MissingValue) {
                    return .{ .failed = .{ .option = argument, .reason = .missing_value } };
                }
                if (err == error.InvalidValue) {
                    return .{ .failed = .{ .option = argument, .reason = .invalid_value } };
                }
                return err;
            };
            if (takes_value) continue;

            if (std.mem.startsWith(u8, argument, "-fcheck=")) {
                const value = argument["-fcheck=".len..];
                if (value.len == 0) {
                    return .{ .failed = .{ .option = argument, .reason = .invalid_value } };
                }
                var parts = std.mem.splitScalar(u8, value, ',');
                while (parts.next()) |part| {
                    if (part.len == 0) {
                        return .{ .failed = .{ .option = argument, .reason = .invalid_value } };
                    }
                    if (std.mem.eql(u8, part, "none")) {
                        result.check_overflow = false;
                        result.check_bounds = false;
                        result.check_null = false;
                        continue;
                    }
                    if (std.mem.eql(u8, part, "overflow")) {
                        result.check_overflow = true;
                        continue;
                    }
                    if (std.mem.eql(u8, part, "bounds")) {
                        result.check_bounds = true;
                        continue;
                    }
                    if (std.mem.eql(u8, part, "null")) {
                        result.check_null = true;
                        continue;
                    }
                    return .{ .failed = .{ .option = argument, .reason = .unsupported } };
                }
            } else if (std.mem.eql(u8, argument, "-fcheck")) {
                return .{ .failed = .{ .option = argument, .reason = .missing_value } };
            } else if (std.mem.eql(u8, argument, "-c")) {
                result.compile_only = true;
            } else if (std.mem.eql(u8, argument, "-E")) {
                result.preprocess_only = true;
            } else if (oneOf(argument, &.{ "-Os", "-Oz" })) {
                result.optimization = 2;
                result.optimize_size = true;
            } else if (argument[1] == 'O') {
                result.optimize_size = false;
                if (argument.len == 2) {
                    result.optimization = 1;
                } else if (argument.len == 3 and argument[2] >= '0' and argument[2] <= '3') {
                    result.optimization = argument[2] - '0';
                } else {
                    return .{ .failed = .{ .option = argument, .reason = .invalid_value } };
                }
            } else if (std.mem.startsWith(u8, argument, "-fvisibility=")) {
                const value = argument["-fvisibility=".len..];
                if (std.mem.eql(u8, value, "default")) {
                    result.visibility = .default;
                } else if (oneOf(value, &.{ "hidden", "internal" })) {
                    result.visibility = .hidden;
                } else if (std.mem.eql(u8, value, "protected")) {
                    result.visibility = .protected;
                } else {
                    return .{ .failed = .{ .option = argument, .reason = .invalid_value } };
                }
            } else if (std.mem.startsWith(u8, argument, "-W") and !std.mem.eql(u8, argument, "-Wfatal-errors")) {
                continue;
            } else if (oneOf(argument, &.{ "-pipe", "-w", "-pedantic", "-fno-common" })) {
                continue;
            } else {
                return .{ .failed = .{ .option = argument, .reason = .unsupported } };
            }
        }
        if (result.preprocess_only or result.dependencies == .instead) try result.takeHeaders(arena);
        return .{ .parsed = result };
    }
};
