const std = @import("std");
const crucible = @import("crucible");

const abi_version: u32 = 1;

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

const Result = extern struct {
    data: ?[*]u8,
    data_len: usize,
    diagnostic_path: ?[*:0]u8,
    diagnostic_line: u32,
    diagnostic_message: ?[*:0]u8,
};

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
    };
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    var settings = crucible.Settings{};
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

    switch (compiled) {
        .object => |bytes| {
            const owned = std.heap.c_allocator.dupe(u8, bytes) catch return .out_of_memory;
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
                return .out_of_memory;
            };
            const message = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{diagnostic.message}, 0) catch {
                std.heap.c_allocator.free(diagnostic_path.ptr[0 .. diagnostic_path.len + 1]);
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
    if (output.data) |data| std.heap.c_allocator.free(data[0..output.data_len]);
    if (output.diagnostic_path) |path| {
        const bytes = std.mem.span(path);
        std.heap.c_allocator.free(bytes.ptr[0 .. bytes.len + 1]);
    }
    if (output.diagnostic_message) |message| {
        const bytes = std.mem.span(message);
        std.heap.c_allocator.free(bytes.ptr[0 .. bytes.len + 1]);
    }
    output.* = .{
        .data = null,
        .data_len = 0,
        .diagnostic_path = null,
        .diagnostic_line = 0,
        .diagnostic_message = null,
    };
}
