const std = @import("std");
const crucible = @import("crucible");

const abi_version: u32 = 2;

const Session = opaque {};

const SessionState = struct {
    threaded_io: std.Io.Threaded = .init_single_threaded,
};

const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    compile_error = 3,
};

const Options = extern struct {
    struct_size: u32,
    abi_version: u32,
    optimization: u8,
    emit: u8,
    flags: u16,
    include_dirs: ?[*]const ?[*:0]const u8,
    include_dir_count: usize,
};

const Warning = extern struct {
    path: ?[*:0]u8,
    line: u32,
    message: ?[*:0]u8,
};

const Result = extern struct {
    data: ?[*]u8,
    data_len: usize,
    diagnostic_path: ?[*:0]u8,
    diagnostic_line: u32,
    diagnostic_message: ?[*:0]u8,
    warnings: ?[*]Warning,
    warning_count: usize,
};

fn freeCString(text: [*:0]u8) void {
    const bytes = std.mem.span(text);
    std.heap.c_allocator.free(bytes.ptr[0 .. bytes.len + 1]);
}

fn makeWarning(item: crucible.Warning) error{OutOfMemory}!Warning {
    const path = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{item.path}, 0);
    errdefer freeCString(path.ptr);
    const message = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{item.message}, 0);
    return .{ .path = path.ptr, .line = item.line, .message = message.ptr };
}

fn copyWarnings(items: []const crucible.Warning, output: *Result) error{OutOfMemory}!void {
    if (items.len == 0) return;
    const list = try std.heap.c_allocator.alloc(Warning, items.len);
    var filled: usize = 0;
    errdefer {
        for (list[0..filled]) |entry| {
            if (entry.path) |path| freeCString(path);
            if (entry.message) |message| freeCString(message);
        }
        std.heap.c_allocator.free(list);
    }
    for (items, 0..) |item, index| {
        list[index] = try makeWarning(item);
        filled += 1;
    }
    output.warnings = list.ptr;
    output.warning_count = list.len;
}

fn destroyResult(output: *Result) void {
    if (output.data) |data| std.heap.c_allocator.free(data[0..output.data_len]);
    if (output.diagnostic_path) |path| freeCString(path);
    if (output.diagnostic_message) |message| freeCString(message);
    if (output.warnings) |warnings| {
        for (0..output.warning_count) |index| {
            const entry = &warnings[index];
            if (entry.path) |path| freeCString(path);
            if (entry.message) |message| freeCString(message);
        }
        std.heap.c_allocator.free(warnings[0..output.warning_count]);
    }
    output.* = .{
        .data = null,
        .data_len = 0,
        .diagnostic_path = null,
        .diagnostic_line = 0,
        .diagnostic_message = null,
        .warnings = null,
        .warning_count = 0,
    };
}

export fn cr_session_create(output: ?*?*Session) callconv(.c) Status {
    const handle = output orelse return .invalid_argument;
    handle.* = null;
    const state = std.heap.c_allocator.create(SessionState) catch return .out_of_memory;
    state.* = .{};
    handle.* = @ptrCast(state);
    return .ok;
}

export fn cr_session_destroy(session: ?*Session) callconv(.c) void {
    if (session) |handle| std.heap.c_allocator.destroy(sessionState(handle));
}

export fn cr_compile(
    session: ?*Session,
    path: ?[*:0]const u8,
    source: ?[*]const u8,
    source_len: usize,
    options: ?*const Options,
    output: ?*Result,
) callconv(.c) Status {
    const result = output orelse return .invalid_argument;
    result.* = .{
        .data = null,
        .data_len = 0,
        .diagnostic_path = null,
        .diagnostic_line = 0,
        .diagnostic_message = null,
        .warnings = null,
        .warning_count = 0,
    };
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    var settings = crucible.Settings{ .warnings = &warnings };
    var preprocessor_options = crucible.Options{};
    if (options) |provided| {
        if (provided.struct_size < @sizeOf(Options) or provided.abi_version != abi_version) {
            return .invalid_argument;
        }
        if (provided.optimization > 3 or provided.emit > 2 or provided.flags & ~@as(u16, 3) != 0) {
            return .invalid_argument;
        }
        settings.optimization = provided.optimization;
        settings.emit = @fromBackingInt(@intCast(provided.emit));
        settings.pic = provided.flags & 1 != 0;
        settings.debug = provided.flags & 2 != 0;
        if (provided.include_dir_count > 0) {
            const dirs = provided.include_dirs orelse return .invalid_argument;
            const copied = arena_allocator.alloc([]const u8, provided.include_dir_count) catch {
                return .out_of_memory;
            };
            for (copied, 0..) |*directory, index| {
                const item = dirs[index] orelse return .invalid_argument;
                directory.* = std.mem.span(item);
            }
            preprocessor_options.directories = copied;
        }
    }

    const state = sessionState(handle);
    const input = if (source) |bytes| bytes[0..source_len] else "";
    const compiled = crucible.compile(
        std.heap.c_allocator,
        arena_allocator,
        state.threaded_io.io(),
        std.mem.span(source_path),
        input,
        preprocessor_options,
        settings,
    ) catch return .out_of_memory;
    copyWarnings(warnings.items, result) catch return .out_of_memory;

    switch (compiled) {
        .object => |bytes| {
            const owned = std.heap.c_allocator.dupe(u8, bytes) catch {
                destroyResult(result);
                return .out_of_memory;
            };
            result.data = owned.ptr;
            result.data_len = owned.len;
            return .ok;
        },
        .failed => |diagnostic| {
            const diagnostic_path = std.fmt.allocPrintSentinel(
                std.heap.c_allocator,
                "{s}",
                .{diagnostic.path},
                0,
            ) catch {
                destroyResult(result);
                return .out_of_memory;
            };
            const message = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{diagnostic.message}, 0) catch {
                freeCString(diagnostic_path.ptr);
                destroyResult(result);
                return .out_of_memory;
            };
            result.diagnostic_path = diagnostic_path;
            result.diagnostic_line = diagnostic.line;
            result.diagnostic_message = message;
            return .compile_error;
        },
    }
}

fn sessionState(session: *Session) *SessionState {
    return @ptrCast(@alignCast(session));
}

export fn cr_result_destroy(result: ?*Result) callconv(.c) void {
    const output = result orelse return;
    destroyResult(output);
}
