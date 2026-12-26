const std = @import("std");
const crucible = @import("crucible");

const abi_version: u32 = 2;

const Session = opaque {};
const Snapshot = opaque {};
const Jit = opaque {};

const SessionState = struct {
    threaded_io: std.Io.Threaded = .init_single_threaded,
    mutex: std.Io.Mutex = .init,
    cancel: crucible.Cancel = .{},
    active_ops: usize = 0,
    pending_cancel: bool = false,
    query_cache: crucible.QueryCache = undefined,
    snapshots: crucible.SnapshotStore = undefined,
};

const Operation = struct {
    state: *SessionState,
    token: crucible.Cancellation,

    fn finish(self: *Operation) void {
        const io = self.state.threaded_io.io();
        self.state.mutex.lockUncancelable(io);
        defer self.state.mutex.unlock(io);
        self.state.active_ops -= 1;
    }
};

const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    compile_error = 3,
    cancelled = 4,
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

const Edit = extern struct {
    start: usize,
    end: usize,
    replacement: ?[*]const u8,
    replacement_len: usize,
};

const Request = struct {
    settings: crucible.Settings,
    preprocessor_options: crucible.Options,
};

const RequestStatus = union(enum) {
    ok: Request,
    failed: Status,
};

fn parseRequest(arena: std.mem.Allocator, options: ?*const Options) error{OutOfMemory}!RequestStatus {
    var request = Request{
        .settings = .{},
        .preprocessor_options = .{},
    };
    if (options) |provided| {
        if (provided.struct_size < @sizeOf(Options) or provided.abi_version != abi_version) {
            return .{ .failed = .invalid_argument };
        }
        if (provided.optimization > 3 or provided.emit > 2 or provided.flags & ~@as(u16, 31) != 0) {
            return .{ .failed = .invalid_argument };
        }
        request.settings.optimization = provided.optimization;
        request.settings.emit = @fromBackingInt(@intCast(provided.emit));
        request.settings.pic = provided.flags & 1 != 0;
        request.settings.debug = provided.flags & 2 != 0;
        request.settings.check_overflow = provided.flags & 4 != 0;
        request.settings.check_bounds = provided.flags & 8 != 0;
        request.settings.check_null = provided.flags & 16 != 0;
        if (provided.include_dir_count > 0) {
            const dirs = provided.include_dirs orelse return .{ .failed = .invalid_argument };
            const copied = arena.alloc([]const u8, provided.include_dir_count) catch return error.OutOfMemory;
            for (copied, 0..) |*directory, index| {
                const item = dirs[index] orelse return .{ .failed = .invalid_argument };
                directory.* = std.mem.span(item);
            }
            request.preprocessor_options.directories = copied;
        }
    }
    return .{ .ok = request };
}

fn emptyResult() Result {
    return .{
        .data = null,
        .data_len = 0,
        .diagnostic_path = null,
        .diagnostic_line = 0,
        .diagnostic_message = null,
        .warnings = null,
        .warning_count = 0,
    };
}

fn beginOperation(session: *Session) ?Operation {
    const state = sessionState(session);
    const io = state.threaded_io.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.pending_cancel) {
        state.pending_cancel = false;
        return null;
    }
    const token = state.cancel.handle();
    state.active_ops += 1;
    return .{ .state = state, .token = token };
}

fn setFailure(output: *Result, diagnostic: crucible.Diagnostic) Status {
    const diagnostic_path = std.fmt.allocPrintSentinel(
        std.heap.c_allocator,
        "{s}",
        .{diagnostic.path},
        0,
    ) catch {
        destroyResult(output);
        return .out_of_memory;
    };
    const message = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{diagnostic.message}, 0) catch {
        freeCString(diagnostic_path.ptr);
        destroyResult(output);
        return .out_of_memory;
    };
    output.diagnostic_path = diagnostic_path;
    output.diagnostic_line = diagnostic.line;
    output.diagnostic_message = message;
    return .compile_error;
}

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

export fn cr_capabilities() callconv(.c) u32 {
    return 1 | 2 | 4 | 8 | 16 | 32 | 64 | 128 | 256 | 512 | 1024;
}

export fn cr_session_create(output: ?*?*Session) callconv(.c) Status {
    const handle = output orelse return .invalid_argument;
    handle.* = null;
    const state = std.heap.c_allocator.create(SessionState) catch return .out_of_memory;
    state.* = .{};
    state.query_cache = crucible.QueryCache.init(std.heap.c_allocator, state.threaded_io.io(), .{});
    state.snapshots = crucible.SnapshotStore.init(std.heap.c_allocator, state.threaded_io.io());
    handle.* = @ptrCast(state);
    return .ok;
}

export fn cr_session_destroy(session: ?*Session) callconv(.c) void {
    if (session) |handle| {
        const state = sessionState(handle);
        state.snapshots.deinit();
        state.query_cache.deinit();
        std.heap.c_allocator.destroy(state);
    }
}

export fn cr_session_cancel(session: ?*Session) callconv(.c) void {
    const handle = session orelse return;
    const state = sessionState(handle);
    const io = state.threaded_io.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.active_ops > 0) {
        state.cancel.cancel();
    } else {
        state.pending_cancel = true;
    }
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
    result.* = emptyResult();
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;
    var operation = beginOperation(handle) orelse return .cancelled;
    defer operation.finish();

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const parsed = parseRequest(arena_allocator, options) catch return .out_of_memory;
    var request = switch (parsed) {
        .ok => |value| value,
        .failed => |status| return status,
    };
    request.settings.warnings = &warnings;
    request.settings.cancel = operation.token;

    const state = sessionState(handle);
    const input = if (source) |bytes| bytes[0..source_len] else "";
    const compiled = crucible.compile(
        std.heap.c_allocator,
        arena_allocator,
        state.threaded_io.io(),
        std.mem.span(source_path),
        input,
        request.preprocessor_options,
        request.settings,
    ) catch |err| switch (err) {
        error.Cancelled => return .cancelled,
        else => return .out_of_memory,
    };
    if (operation.token.isCancelled()) return .cancelled;
    copyWarnings(warnings.items, result) catch return .out_of_memory;

    switch (compiled) {
        .object => |bytes| {
            const owned = std.heap.c_allocator.dupe(u8, bytes) catch {
                destroyResult(result);
                return .out_of_memory;
            };
            if (operation.token.isCancelled()) {
                std.heap.c_allocator.free(owned);
                destroyResult(result);
                return .cancelled;
            }
            result.data = owned.ptr;
            result.data_len = owned.len;
            return .ok;
        },
        .failed => |diagnostic| return setFailure(result, diagnostic),
    }
}

export fn cr_query(
    session: ?*Session,
    path: ?[*:0]const u8,
    source: ?[*]const u8,
    source_len: usize,
    options: ?*const Options,
    kind: c_int,
    output: ?*Result,
) callconv(.c) Status {
    const result = output orelse return .invalid_argument;
    result.* = emptyResult();
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;
    const query_kind: crucible.QueryKind = switch (kind) {
        0 => .tokens,
        1 => .ast,
        else => return .invalid_argument,
    };
    var operation = beginOperation(handle) orelse return .cancelled;
    defer operation.finish();

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const parsed = parseRequest(arena_allocator, options) catch return .out_of_memory;
    var request = switch (parsed) {
        .ok => |value| value,
        .failed => |status| return status,
    };
    request.settings.warnings = &warnings;
    request.settings.cancel = operation.token;

    const state = sessionState(handle);
    const input = if (source) |bytes| bytes[0..source_len] else "";
    const queried = state.query_cache.query(
        arena_allocator,
        std.mem.span(source_path),
        input,
        request.preprocessor_options,
        request.settings,
        query_kind,
    ) catch |err| switch (err) {
        error.Cancelled => return .cancelled,
        else => return .out_of_memory,
    };
    if (operation.token.isCancelled()) return .cancelled;
    copyWarnings(warnings.items, result) catch return .out_of_memory;
    switch (queried) {
        .data => |bytes| {
            const owned = std.heap.c_allocator.dupe(u8, bytes) catch {
                destroyResult(result);
                return .out_of_memory;
            };
            if (operation.token.isCancelled()) {
                std.heap.c_allocator.free(owned);
                destroyResult(result);
                return .cancelled;
            }
            result.data = owned.ptr;
            result.data_len = owned.len;
            return .ok;
        },
        .failed => |diagnostic| return setFailure(result, diagnostic),
    }
}

export fn cr_snapshot_update(
    session: ?*Session,
    path: ?[*:0]const u8,
    source: ?[*]const u8,
    source_len: usize,
    options: ?*const Options,
    output: ?*?*Snapshot,
) callconv(.c) Status {
    const snapshot_output = output orelse return .invalid_argument;
    snapshot_output.* = null;
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const parsed = parseRequest(arena.allocator(), options) catch return .out_of_memory;
    const request = switch (parsed) {
        .ok => |value| value,
        .failed => |status| return status,
    };

    const state = sessionState(handle);
    const input = if (source) |bytes| bytes[0..source_len] else "";
    const change = state.snapshots.update(
        std.mem.span(source_path),
        input,
        request.preprocessor_options,
        request.settings,
    ) catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => return .invalid_argument,
    };
    snapshot_output.* = @ptrCast(change.snapshot.retain());
    return .ok;
}

export fn cr_snapshot_apply(
    session: ?*Session,
    snapshot: ?*const Snapshot,
    edits: ?[*]const Edit,
    edit_count: usize,
    output: ?*?*Snapshot,
) callconv(.c) Status {
    const snapshot_output = output orelse return .invalid_argument;
    snapshot_output.* = null;
    const handle = session orelse return .invalid_argument;
    const base = snapshot orelse return .invalid_argument;
    if (edit_count > 0 and edits == null) return .invalid_argument;

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const converted = arena.allocator().alloc(crucible.SnapshotEdit, edit_count) catch return .out_of_memory;
    if (edit_count > 0) {
        const source_edits = edits.?;
        for (0..edit_count) |index| {
            const edit = source_edits[index];
            if (edit.replacement_len > 0 and edit.replacement == null) return .invalid_argument;
            converted[index] = .{
                .start = edit.start,
                .end = edit.end,
                .replacement = if (edit.replacement) |bytes| bytes[0..edit.replacement_len] else "",
            };
        }
    }

    const state = sessionState(handle);
    const change = state.snapshots.applyFrom(snapshotFromHandle(base), converted) catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => return .invalid_argument,
    };
    snapshot_output.* = @ptrCast(change.snapshot.retain());
    return .ok;
}

export fn cr_snapshot_query(
    session: ?*Session,
    snapshot: ?*const Snapshot,
    kind: c_int,
    output: ?*Result,
) callconv(.c) Status {
    const result = output orelse return .invalid_argument;
    result.* = emptyResult();
    const handle = session orelse return .invalid_argument;
    const base = snapshot orelse return .invalid_argument;
    const query_kind: crucible.QueryKind = switch (kind) {
        0 => .tokens,
        1 => .ast,
        else => return .invalid_argument,
    };
    var operation = beginOperation(handle) orelse return .cancelled;
    defer operation.finish();

    const source_snapshot = snapshotFromHandle(base);
    const queried = switch (query_kind) {
        .tokens => source_snapshot.tokens(operation.token),
        .ast => source_snapshot.ast(operation.token),
    };
    const view = queried catch |err| switch (err) {
        error.Cancelled => return .cancelled,
        else => return .out_of_memory,
    };
    if (operation.token.isCancelled()) return .cancelled;
    copyWarnings(view.warnings, result) catch return .out_of_memory;
    if (view.diagnostic) |diagnostic| return setFailure(result, diagnostic);

    const owned = std.heap.c_allocator.dupe(u8, view.data) catch {
        destroyResult(result);
        return .out_of_memory;
    };
    if (operation.token.isCancelled()) {
        std.heap.c_allocator.free(owned);
        destroyResult(result);
        return .cancelled;
    }
    result.data = owned.ptr;
    result.data_len = owned.len;
    return .ok;
}

export fn cr_snapshot_release(snapshot: ?*Snapshot) callconv(.c) void {
    const handle = snapshot orelse return;
    snapshotFromHandle(handle).release();
}

export fn cr_jit_compile(
    session: ?*Session,
    path: ?[*:0]const u8,
    source: ?[*]const u8,
    source_len: usize,
    options: ?*const Options,
    output: ?*Result,
    jit_output: ?*?*Jit,
) callconv(.c) Status {
    const result = output orelse return .invalid_argument;
    result.* = emptyResult();
    const jit_slot = jit_output orelse return .invalid_argument;
    jit_slot.* = null;
    const handle = session orelse return .invalid_argument;
    const source_path = path orelse return .invalid_argument;
    if (source_len > 0 and source == null) return .invalid_argument;
    var operation = beginOperation(handle) orelse return .cancelled;
    defer operation.finish();

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    var warnings: std.ArrayList(crucible.Warning) = .empty;
    const parsed = parseRequest(arena_allocator, options) catch return .out_of_memory;
    var request = switch (parsed) {
        .ok => |value| value,
        .failed => |status| return status,
    };
    if (request.settings.emit != .object) return .invalid_argument;
    request.settings.warnings = &warnings;
    request.settings.cancel = operation.token;

    const state = sessionState(handle);
    const input = if (source) |bytes| bytes[0..source_len] else "";
    const compiled = crucible.compileJit(
        std.heap.c_allocator,
        arena_allocator,
        state.threaded_io.io(),
        std.mem.span(source_path),
        input,
        request.preprocessor_options,
        request.settings,
    ) catch |err| switch (err) {
        error.Cancelled => return .cancelled,
        else => return .out_of_memory,
    };
    if (operation.token.isCancelled()) {
        switch (compiled) {
            .jit => |jit| jit.deinit(),
            .failed => {},
        }
        return .cancelled;
    }
    copyWarnings(warnings.items, result) catch return .out_of_memory;
    switch (compiled) {
        .jit => |jit| {
            jit_slot.* = @ptrCast(jit);
            return .ok;
        },
        .failed => |diagnostic| return setFailure(result, diagnostic),
    }
}

export fn cr_jit_lookup(jit: ?*Jit, name: ?[*:0]const u8) callconv(.c) ?*anyopaque {
    const handle = jit orelse return null;
    const text = name orelse return null;
    const implementation: *crucible.Jit = @ptrCast(@alignCast(handle));
    const symbol: [:0]const u8 = std.mem.span(text);
    return implementation.lookup(symbol);
}

export fn cr_jit_destroy(jit: ?*Jit) callconv(.c) void {
    const handle = jit orelse return;
    const implementation: *crucible.Jit = @ptrCast(@alignCast(handle));
    implementation.deinit();
}

fn sessionState(session: *Session) *SessionState {
    return @ptrCast(@alignCast(session));
}

fn snapshotFromHandle(snapshot: *const Snapshot) *const crucible.Snapshot {
    return @ptrCast(@alignCast(snapshot));
}

export fn cr_result_destroy(result: ?*Result) callconv(.c) void {
    const output = result orelse return;
    destroyResult(output);
}
