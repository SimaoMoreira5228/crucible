const std = @import("std");
const pack = @import("pp/pack.zig");
const linkage_mod = @import("pp/linkage.zig");
const target_mod = @import("pp/target.zig");
const print = @import("pp/print.zig");
const support = @import("support.zig");
const c = @import("ingot");
const Preprocessor = @import("pp/preprocessor.zig").Preprocessor;
const Options = @import("pp/preprocessor.zig").Options;
pub const IncludeProbe = @import("pp/preprocessor.zig").IncludeProbe;
const Token = @import("pp/token.zig").Token;
const Parser = @import("parse/parser.zig").Parser;
const context = @import("lower/context.zig");
const debug = @import("lower/debug.zig");
const module = @import("lower/module.zig");
const types = @import("sema/types.zig");
const cancel_mod = @import("cancel.zig");
const conventions_mod = @import("lower/callconv.zig");
const gc_mod = @import("lower/gc.zig");
const semantic_capsule = @import("parse/capsule.zig");
const ast = @import("parse/ast.zig");

pub const Diagnostic = struct {
    // NOTE: empty when the problem is not at a place in a file.
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
};

pub const Warning = @import("pp/preprocessor.zig").Diagnostic;

pub const Emit = enum { object, ir, preprocessed };

pub const Visibility = ast.Visibility;

// NOTE: the SSE extensions past the x86-64 baseline that code may be generated for.
pub const SseLevel = enum(u8) {
    baseline,
    ssse3,
    sse41,

    pub fn features(self: SseLevel) u32 {
        const c_api = @import("ingot");
        return switch (self) {
            .baseline => 0,
            .ssse3 => c_api.IG_FEATURE_SSSE3,
            .sse41 => c_api.IG_FEATURE_SSSE3 | c_api.IG_FEATURE_SSE41,
        };
    }
};

pub const Settings = struct {
    optimization: u8 = 0,
    optimize_size: bool = false,
    emit: Emit = .object,
    // NOTE: position independent code, as a shared library needs.
    pic: bool = false,
    keep_frame_pointer: bool = false,
    stack_protector: bool = true,
    cet: bool = true,
    avx2: bool = false,
    // NOTE: line numbers for debuggers.
    debug: bool = false,
    // NOTE: a file INGOT appends what code generation did and why, for `ingot explain --codegen`.
    codegen_report: ?[:0]const u8 = null,
    check_overflow: bool = false,
    check_bounds: bool = false,
    check_null: bool = false,
    c89: bool = false,
    wrap_signed: bool = false,
    strict_aliasing: bool = true,
    sse: SseLevel = .baseline,
    // NOTE: the visibility of a definition that names none.
    visibility: Visibility = .default,
    warnings_are_errors: bool = false,
    // NOTE: given the path of every file included, in no particular order.
    includes: ?*std.ArrayList([]const u8) = null,
    probes: ?*std.ArrayList(IncludeProbe) = null,
    // NOTE: diagnostics that did not stop compilation, in emission order.
    warnings: ?*std.ArrayList(Warning) = null,
    semantic_cache: ?*semantic_capsule.Cache = null,
    verify_capsules: bool = false,
    cancel: ?cancel_mod.Cancellation = null,
};

pub const Result = union(enum) {
    // NOTE: an ELF object, the textual IR or the preprocessed source, allocated in the arena.
    object: []const u8,
    failed: Diagnostic,
};

fn failure(arena: std.mem.Allocator, path: []const u8, line: u32, message: []const u8) !Result {
    return .{ .failed = try makeDiagnostic(arena, path, line, message) };
}

fn makeDiagnostic(
    arena: std.mem.Allocator,
    path: []const u8,
    line: u32,
    message: []const u8,
) !Diagnostic {
    return .{
        .path = if (path.len > 0) try arena.dupe(u8, path) else "",
        .line = line,
        .message = if (message.len > 0) try arena.dupe(u8, message) else "",
    };
}

fn copyProbes(
    arena: std.mem.Allocator,
    output: ?*std.ArrayList(IncludeProbe),
    probes: []const IncludeProbe,
) !void {
    const list = output orelse return;
    for (probes) |probe| {
        try list.append(arena, .{
            .name = try arena.dupe(u8, probe.name),
            .angled = probe.angled,
            .next = probe.next,
            .found = probe.found,
            .from_path = try arena.dupe(u8, probe.from_path),
            .from_directory = probe.from_directory,
            .resolved_path = if (probe.resolved_path) |path| try arena.dupe(u8, path) else null,
        });
    }
}

fn copyWarnings(
    arena: std.mem.Allocator,
    output: ?*std.ArrayList(Warning),
    warnings: []const Warning,
) !void {
    const list = output orelse return;
    for (warnings) |warning| {
        try list.append(arena, .{
            .path = if (warning.path.len > 0) try arena.dupe(u8, warning.path) else "",
            .line = warning.line,
            .message = if (warning.message.len > 0) try arena.dupe(u8, warning.message) else "",
        });
    }
}

fn checkpoint(settings: Settings) error{Cancelled}!void {
    if (settings.cancel) |cancel| try cancel.check();
}

// NOTE: `arena` holds everything about the translation unit and may be freed once the result is used.
pub fn compile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings: Settings,
) !Result {
    try checkpoint(settings);
    const capsule_cache = preprocessor_options.preprocessor_cache;
    const semantic_cache = settings.semantic_cache;
    if (!settings.verify_capsules or (capsule_cache == null and semantic_cache == null)) {
        return compilePass(gpa, arena, io, path, source, preprocessor_options, settings);
    }
    const hits_before = if (capsule_cache) |cache| cache.stats().hits else 0;
    const semantic_hits_before = if (semantic_cache) |cache| cache.stats().hits else 0;

    var reused_state: std.heap.ArenaAllocator = .init(gpa);
    defer reused_state.deinit();
    var reused_warnings: std.ArrayList(Warning) = .empty;
    var reused_includes: std.ArrayList([]const u8) = .empty;
    var reused_settings = settings;
    reused_settings.verify_capsules = false;
    reused_settings.warnings = &reused_warnings;
    reused_settings.includes = &reused_includes;
    const reused = try compilePass(
        gpa,
        reused_state.allocator(),
        io,
        path,
        source,
        preprocessor_options,
        reused_settings,
    );
    const capsule_hit = capsule_cache != null and capsule_cache.?.stats().hits > hits_before;
    const semantic_hit = semantic_cache != null and semantic_cache.?.stats().hits > semantic_hits_before;
    if (!capsule_hit and !semantic_hit) {
        return commitPass(arena, settings, reused, reused_warnings.items, reused_includes.items);
    }

    var clean_state: std.heap.ArenaAllocator = .init(gpa);
    defer clean_state.deinit();
    var clean_warnings: std.ArrayList(Warning) = .empty;
    var clean_includes: std.ArrayList([]const u8) = .empty;
    var clean_options = preprocessor_options;
    clean_options.cache = null;
    clean_options.preprocessor_cache = null;
    var clean_settings = settings;
    clean_settings.verify_capsules = false;
    clean_settings.semantic_cache = null;
    clean_settings.warnings = &clean_warnings;
    clean_settings.includes = &clean_includes;
    const clean = try compilePass(
        gpa,
        clean_state.allocator(),
        io,
        path,
        source,
        clean_options,
        clean_settings,
    );

    if (mismatchReason(
        reused,
        clean,
        reused_warnings.items,
        clean_warnings.items,
        reused_includes.items,
        clean_includes.items,
    )) |reason| {
        const message = try std.fmt.allocPrint(arena, "capsule verification mismatch: {s}", .{reason});
        return .{ .failed = .{
            .path = if (path.len > 0) try arena.dupe(u8, path) else "",
            .line = 0,
            .message = message,
        } };
    }
    return commitPass(arena, settings, reused, reused_warnings.items, reused_includes.items);
}

fn commitPass(
    arena: std.mem.Allocator,
    settings: Settings,
    result: Result,
    warnings: []const Warning,
    includes: []const []const u8,
) !Result {
    try copyWarnings(arena, settings.warnings, warnings);
    if (settings.includes) |list| {
        for (includes) |item| try list.append(arena, try arena.dupe(u8, item));
    }
    return switch (result) {
        .object => |bytes| .{ .object = try arena.dupe(u8, bytes) },
        .failed => |diagnostic| .{ .failed = .{
            .path = if (diagnostic.path.len > 0) try arena.dupe(u8, diagnostic.path) else "",
            .line = diagnostic.line,
            .message = if (diagnostic.message.len > 0) try arena.dupe(u8, diagnostic.message) else "",
        } },
    };
}

fn mismatchReason(
    reused: Result,
    clean: Result,
    reused_warnings: []const Warning,
    clean_warnings: []const Warning,
    reused_includes: []const []const u8,
    clean_includes: []const []const u8,
) ?[]const u8 {
    switch (reused) {
        .object => |first| switch (clean) {
            .object => |second| if (!std.mem.eql(u8, first, second)) return "output differs",
            .failed => return "compile outcome differs",
        },
        .failed => |first| switch (clean) {
            .object => return "compile outcome differs",
            .failed => |second| {
                if (first.line != second.line or
                    !std.mem.eql(u8, first.path, second.path) or
                    !std.mem.eql(u8, first.message, second.message))
                {
                    return "diagnostic differs";
                }
            },
        },
    }
    if (reused_warnings.len != clean_warnings.len) return "warnings differ";
    for (reused_warnings, clean_warnings) |first, second| {
        if (first.line != second.line or
            !std.mem.eql(u8, first.path, second.path) or
            !std.mem.eql(u8, first.message, second.message))
        {
            return "warnings differ";
        }
    }
    if (!sameIncludes(reused_includes, clean_includes)) return "dependencies differ";
    return null;
}

fn sameIncludes(first: []const []const u8, second: []const []const u8) bool {
    if (first.len != second.len) return false;
    for (first) |item| {
        if (!containsString(second, item)) return false;
    }
    return true;
}

fn containsString(items: []const []const u8, wanted: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, wanted)) return true;
    }
    return false;
}

const Lowered = union(enum) {
    failed: Diagnostic,
    preprocessed: []const u8,
    ready: struct {
        context: *c.ig_context,
        module: *c.ig_module,
    },
};

fn prepare(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings: Settings,
) !Lowered {
    try checkpoint(settings);
    var frontend_state = std.heap.ArenaAllocator.init(gpa);
    defer frontend_state.deinit();
    const frontend = frontend_state.allocator();

    var supported = preprocessor_options;
    supported.attributes = &support.attributes;
    supported.builtins = &support.builtins;
    supported.cancel = settings.cancel;
    var pp = try Preprocessor.init(gpa, frontend, io, supported);
    defer pp.deinit();
    // NOTE: not in `frontend`, where each size it outgrew would stay allocated.
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    pp.start(path, source) catch return .{ .failed = try makeDiagnostic(arena, "", 0, "cannot read the source") };
    while (true) {
        const token = pp.next() catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            else => {
                try copyWarnings(arena, settings.warnings, pp.warnings.items);
                return .{ .failed = try makeDiagnostic(
                    arena,
                    pp.diagnostic.path,
                    pp.diagnostic.line,
                    pp.diagnostic.message,
                ) };
            },
        };
        if (token.kind == .end) break;
        try tokens.append(gpa, token);
    }
    try checkpoint(settings);
    try copyWarnings(arena, settings.warnings, pp.warnings.items);
    if (settings.warnings_are_errors and pp.warnings.items.len > 0) {
        const first = pp.warnings.items[0];
        return .{ .failed = try makeDiagnostic(arena, first.path, first.line, first.message) };
    }
    try copyProbes(arena, settings.probes, pp.probes.items);
    if (settings.includes) |includes| {
        var paths = pp.loaded.keyIterator();
        while (paths.next()) |found| {
            const owned = try arena.dupe(u8, found.*);
            try includes.append(arena, owned);
        }
        for (pp.embedded.items) |found| {
            const owned = try arena.dupe(u8, found);
            try includes.append(arena, owned);
        }
    }
    if (settings.emit == .preprocessed) {
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try print.write(&text.writer, &pp, tokens.items);
        return .{ .preprocessed = try arena.dupe(u8, text.written()) };
    }
    var packing: std.ArrayList(pack.Change) = .empty;
    if (try pack.changes(frontend, &pp, &packing)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, "unsupported #pragma pack") };
    }
    var linkage: linkage_mod.Linkage = .{};
    if (try linkage_mod.collect(frontend, &pp, &linkage)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, "unsupported #pragma weak or visibility") };
    }
    var target_changes: std.ArrayList(target_mod.Change) = .empty;
    if (try target_mod.collect(frontend, &pp, &target_changes)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, "unsupported #pragma GCC pop_options") };
    }
    var conventions: std.ArrayList(conventions_mod.Definition) = .empty;
    if (try conventions_mod.parsePragmas(frontend, pp.pragmas.items, &conventions)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, bad.message) };
    }
    var gc_strategies: std.ArrayList(gc_mod.Strategy) = .empty;
    if (try gc_mod.parsePragmas(frontend, pp.pragmas.items, &gc_strategies)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, bad.message) };
    }
    for (pp.pragmas.items) |pragma| {
        const pragma_tokens = pragma.tokens;
        if (pragma_tokens.len == 0 or !std.mem.eql(u8, pragma_tokens[0].text, "ingot")) continue;
        if (pragma_tokens.len >= 2 and (std.mem.eql(u8, pragma_tokens[1].text, "callconv") or
            std.mem.eql(u8, pragma_tokens[1].text, "gc_strategy"))) continue;
        const name = if (pragma_tokens[0].file < pp.file_names.items.len) pp.file_names.items[pragma_tokens[0].file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, pragma_tokens[0].line, "unsupported ingot pragma") };
    }
    var parser = try Parser.init(gpa, frontend, &pp.identifiers, tokens.items);
    parser.capsule_cache = settings.semantic_cache;
    parser.cancel = settings.cancel;
    if (settings.semantic_cache != null) {
        for (pp.file_names.items, 0..) |name, index| {
            if (std.mem.eql(u8, name, path)) {
                parser.capsule_skip_file = @intCast(index);
                break;
            }
        }
    }
    const tree = parser.parse() catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => return .{ .failed = try makeDiagnostic(
            arena,
            if (parser.diagnostic.file < pp.file_names.items.len) pp.file_names.items[parser.diagnostic.file] else "",
            parser.diagnostic.line,
            parser.diagnostic.message,
        ) },
    };
    try checkpoint(settings);

    const ig = c.ig_context_new() orelse return error.OutOfMemory;
    var keep_context = false;
    defer if (!keep_context) c.ig_context_free(ig);
    var body_scratch: std.heap.ArenaAllocator = .init(gpa);
    defer body_scratch.deinit();
    const ig_module = c.ig_module_new(ig, "crucible") orelse return error.OutOfMemory;
    if (try conventions_mod.registerModule(frontend, ig_module, conventions.items)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, bad.message) };
    }
    if (try gc_mod.registerModule(frontend, ig_module, gc_strategies.items)) |bad| {
        const name = if (bad.file < pp.file_names.items.len) pp.file_names.items[bad.file] else "";
        return .{ .failed = try makeDiagnostic(arena, name, bad.line, bad.message) };
    }
    var lowering = context.Context{
        .gpa = gpa,
        .arena = frontend,
        .body_scratch = &body_scratch,
        .validation_cache = settings.semantic_cache,
        .check_overflow = settings.check_overflow,
        .check_bounds = settings.check_bounds,
        .check_null = settings.check_null,
        .c89 = settings.c89,
        .wrap_signed = settings.wrap_signed,
        .strict_aliasing = settings.strict_aliasing,
        .avx2 = settings.avx2,
        .features = settings.sse.features() | @as(u32, if (settings.avx2) target_mod.avx2 else 0),
        .target_changes = target_changes.items,
        .memory_locals = settings.optimization == 0,
        .default_visibility = settings.visibility,
        .cancel = settings.cancel,
        .tree = &tree,
        .tokens = tokens.items,
        .packing = packing.items,
        .visibility_changes = linkage.visibility.items,
        .conventions = conventions.items,
        .gc_strategies = gc_strategies.items,
        .names = &pp.identifiers,
        .context = ig,
        .module = ig_module,
        .types = try types.Table.init(frontend),
    };
    for (linkage.weak.items) |name| try lowering.weak.put(frontend, name.id, tree.root());
    const has_secret = treeHasSecret(&tree);
    // NOTE: what is checked after lowering needs to say where it found a problem.
    const needs_locations = has_secret or
        std.mem.indexOfScalar(ast.Tag, tree.nodes.items(.tag), .assembly) != null;
    if (settings.debug or needs_locations) {
        lowering.debug_files = try addFiles(frontend, lowering.module, path, pp.file_names.items);
    }
    if (settings.debug) {
        lowering.debug = try frontend.create(debug.State);
        lowering.debug.?.* = .{};
    }
    try defineVaList(&lowering);
    if (try module.hasDeferred(&lowering)) {
        if (try validateDeferred(gpa, arena, &lowering)) |diagnostic| {
            const name = if (diagnostic.file < pp.file_names.items.len) pp.file_names.items[diagnostic.file] else "";
            return .{ .failed = try makeDiagnostic(arena, name, diagnostic.line, diagnostic.message) };
        }
    }
    try checkpoint(settings);
    module.translationUnit(&lowering) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        error.CompileFailed => {
            const diagnostic = lowering.diagnostic;
            const name = if (diagnostic.file < pp.file_names.items.len) pp.file_names.items[diagnostic.file] else "";
            return .{ .failed = try makeDiagnostic(arena, name, diagnostic.line, diagnostic.message) };
        },
        else => return err,
    };

    try checkpoint(settings);
    const verified = c.ig_module_verify(lowering.module);
    if (verified != c.IG_OK) {
        return .{ .failed = try internalDiagnostic(arena, "the lowered module does not verify", verified) };
    }
    if (has_secret) {
        var ct_violation = std.mem.zeroes(c.ig_ct_violation);
        const ct_status = c.ig_module_check_constant_time(lowering.module, &ct_violation);
        if (ct_status == c.IG_ERROR_UNDEFINED_BEHAVIOR) {
            const file: []const u8 = if (ct_violation.file != null and ct_violation.file_len > 0)
                ct_violation.file[0..ct_violation.file_len]
            else
                path;
            const rule = if (ct_violation.rule != null) std.mem.span(ct_violation.rule) else "secret value misuse";
            const function: []const u8 = if (ct_violation.function != null and ct_violation.function_len > 0)
                ct_violation.function[0..ct_violation.function_len]
            else
                "";
            const message = if (function.len > 0)
                try std.fmt.allocPrint(arena, "constant-time check failed in {s}: {s}", .{ function, rule })
            else
                try std.fmt.allocPrint(arena, "constant-time check failed: {s}", .{rule});
            return .{ .failed = try makeDiagnostic(arena, file, ct_violation.line, message) };
        }
        if (ct_status != c.IG_OK) {
            return .{ .failed = try internalDiagnostic(arena, "constant-time check failed", ct_status) };
        }
    }

    try checkpoint(settings);
    frontend_state.deinit();
    frontend_state = .init(gpa);
    keep_context = true;
    return .{ .ready = .{ .context = ig, .module = lowering.module } };
}

fn compilePass(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings: Settings,
) !Result {
    try checkpoint(settings);
    const lowered = try prepare(gpa, arena, io, path, source, preprocessor_options, settings);
    try checkpoint(settings);
    switch (lowered) {
        .failed => |diagnostic| return .{ .failed = diagnostic },
        .preprocessed => |bytes| return .{ .object = bytes },
        .ready => |unit| {
            defer c.ig_context_free(unit.context);
            var data: [*c]u8 = null;
            var size: usize = 0;
            const target = c.ig_target_host(unit.context) orelse return .{ .failed = .{
                .message = "unsupported host",
            } };
            var options = std.mem.zeroes(c.ig_options);
            options.opt_level = settings.optimization;
            options.optimize_size = @intFromBool(settings.optimize_size);
            options.pic = @intFromBool(settings.pic);
            options.keep_frame_pointer = @intFromBool(settings.keep_frame_pointer);
            options.no_stack_protector = @intFromBool(!settings.stack_protector);
            options.no_cet = @intFromBool(!settings.cet);
            options.debug_info = @intFromBool(settings.debug);
            options.features = settings.sse.features() | @as(u32, if (settings.avx2) c.IG_FEATURE_AVX2 else 0);
            if (settings.codegen_report) |report_path| options.codegen_report = report_path.ptr;
            if (settings.emit == .ir) {
                const optimized = c.ig_module_optimize(unit.module, target, &options);
                if (optimized != c.IG_OK) {
                    return .{ .failed = try internalDiagnostic(arena, "optimization failed", optimized) };
                }
                if (c.ig_module_print(unit.module, &data, &size) != c.IG_OK) return error.OutOfMemory;
                defer c.ig_free(data);
                try checkpoint(settings);
                return .{ .object = try arena.dupe(u8, data[0..size]) };
            }
            if (try asmDiagnostic(arena, path, unit.module, target)) |diagnostic| return .{ .failed = diagnostic };
            try checkpoint(settings);
            const generated = c.ig_compile_object_mem(unit.module, target, &options, &data, &size);
            if (generated != c.IG_OK) {
                return .{ .failed = try internalDiagnostic(arena, "code generation failed", generated) };
            }
            defer c.ig_free(data);
            try checkpoint(settings);
            return .{ .object = try arena.dupe(u8, data[0..size]) };
        },
    }
}

pub const Jit = struct {
    allocator: std.mem.Allocator,
    context: *c.ig_context,
    jit: *c.ig_jit,

    pub fn deinit(self: *Jit) void {
        c.ig_jit_free(self.jit);
        c.ig_context_free(self.context);
        self.allocator.destroy(self);
    }

    pub fn lookup(self: *Jit, name: [:0]const u8) ?*anyopaque {
        return c.ig_jit_lookup(self.jit, name.ptr);
    }
};

pub const JitResult = union(enum) {
    jit: *Jit,
    failed: Diagnostic,
};

pub fn compileJit(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    preprocessor_options: Options,
    settings_input: Settings,
) !JitResult {
    var settings = settings_input;
    settings.emit = .object;
    try checkpoint(settings);
    const lowered = try prepare(gpa, arena, io, path, source, preprocessor_options, settings);
    try checkpoint(settings);
    switch (lowered) {
        .failed => |diagnostic| return .{ .failed = diagnostic },
        .preprocessed => unreachable,
        .ready => |unit| {
            var keep_context = false;
            defer if (!keep_context) c.ig_context_free(unit.context);
            const target = c.ig_target_host(unit.context) orelse return .{ .failed = .{
                .message = "unsupported host",
            } };
            if (try asmDiagnostic(arena, path, unit.module, target)) |diagnostic| return .{ .failed = diagnostic };
            try checkpoint(settings);
            const jit = c.ig_jit_new(unit.context, target) orelse return error.OutOfMemory;
            var added = false;
            defer if (!added) c.ig_jit_free(jit);
            var options = std.mem.zeroes(c.ig_options);
            options.opt_level = settings.optimization;
            options.optimize_size = @intFromBool(settings.optimize_size);
            options.pic = @intFromBool(settings.pic);
            options.keep_frame_pointer = @intFromBool(settings.keep_frame_pointer);
            options.no_stack_protector = @intFromBool(!settings.stack_protector);
            options.no_cet = @intFromBool(!settings.cet);
            options.debug_info = @intFromBool(settings.debug);
            options.features = settings.sse.features() | @as(u32, if (settings.avx2) c.IG_FEATURE_AVX2 else 0);
            const status = c.ig_jit_add_module(jit, unit.module, &options);
            if (status != c.IG_OK) {
                return .{ .failed = try internalDiagnostic(arena, "JIT compilation failed", status) };
            }
            if (settings.cancel) |cancel| cancel.check() catch {
                c.ig_jit_free(jit);
                return error.Cancelled;
            };
            added = true;
            const handle = try gpa.create(Jit);
            handle.* = .{
                .allocator = gpa,
                .context = unit.context,
                .jit = jit,
            };
            keep_context = true;
            return .{ .jit = handle };
        },
    }
}

fn validateDeferred(
    gpa: std.mem.Allocator,
    output_arena: std.mem.Allocator,
    input: *const context.Context,
) !?context.Diagnostic {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const ig = c.ig_context_new() orelse return error.OutOfMemory;
    defer c.ig_context_free(ig);
    var body_scratch: std.heap.ArenaAllocator = .init(gpa);
    defer body_scratch.deinit();
    var validation = context.Context{
        .gpa = gpa,
        .arena = arena,
        .body_scratch = &body_scratch,
        .validation_cache = input.validation_cache,
        .check_overflow = input.check_overflow,
        .check_bounds = input.check_bounds,
        .check_null = input.check_null,
        .c89 = input.c89,
        .avx2 = input.avx2,
        .features = input.features,
        .target_changes = input.target_changes,
        .memory_locals = input.memory_locals,
        .cancel = input.cancel,
        .tree = input.tree,
        .tokens = input.tokens,
        .packing = input.packing,
        .conventions = input.conventions,
        .gc_strategies = input.gc_strategies,
        .names = input.names,
        .context = ig,
        .module = c.ig_module_new(ig, "validation") orelse return error.OutOfMemory,
        .types = try types.Table.init(arena),
    };
    try defineVaList(&validation);
    module.validateDeferred(&validation) catch |err| switch (err) {
        error.CompileFailed => {
            var diagnostic = validation.diagnostic;
            diagnostic.message = try output_arena.dupe(u8, diagnostic.message);
            return diagnostic;
        },
        else => return err,
    };
    return null;
}

// NOTE: the file being compiled goes first, as debuggers name the unit after it.
fn treeHasSecret(tree: *const ast.Ast) bool {
    var notes = tree.notes.valueIterator();
    while (notes.next()) |note| {
        if (note.secret) return true;
    }
    return false;
}

fn addFiles(arena: std.mem.Allocator, target: *c.ig_module, path: []const u8, names: []const []const u8) ![]const u32 {
    var main: u32 = 0;
    if (c.ig_module_add_file(target, try arena.dupeSentinel(u8, path, 0), &main) != c.IG_OK) return error.OutOfMemory;
    const numbers = try arena.alloc(u32, names.len);
    for (names, numbers) |name, *number| {
        if (c.ig_module_add_file(target, try arena.dupeSentinel(u8, name, 0), number) != c.IG_OK) return error.OutOfMemory;
    }
    return numbers;
}

fn internalDiagnostic(arena: std.mem.Allocator, what: []const u8, status: c.ig_status) !Diagnostic {
    const reason = std.mem.span(c.ig_status_string(status));
    const message = try std.fmt.allocPrint(arena, "internal error: {s}: {s}", .{ what, reason });
    return .{ .message = message };
}

// NOTE: names the inline assembly the backend cannot take, which compiling would report without saying which.
fn asmDiagnostic(arena: std.mem.Allocator, path: []const u8, unit: ?*c.ig_module, target: ?*c.ig_target) !?Diagnostic {
    var problem = std.mem.zeroes(c.ig_asm_problem);
    const status = c.ig_module_check_asm(unit, target, &problem);
    if (status == c.IG_OK) return null;
    if (status != c.IG_ERROR_UNSUPPORTED) return try internalDiagnostic(arena, "inline assembly check failed", status);

    const file: []const u8 = if (problem.file != null and problem.file_len > 0)
        problem.file[0..problem.file_len]
    else
        path;
    const message = try arena.dupe(u8, std.mem.sliceTo(&problem.message, 0));
    return try makeDiagnostic(arena, file, problem.line, message);
}

// NOTE: the x86-64 `va_list`, an array of one record so that it is passed by address.
fn defineVaList(ctx: *context.Context) !void {
    const layout = try ctx.arena.create(types.Record);
    layout.* = .{ .is_union = false, .complete = true, .size = 24, .alignment = 8 };
    const element = try ctx.types.add(ctx.arena, .{ .kind = .record, .record = layout });
    ctx.va_list = try ctx.types.add(ctx.arena, .{ .kind = .array, .child = element, .count = 1 });
}
