const std = @import("std");
const builtin = @import("builtin");
const lsp = @import("../lsp.zig");
const session_mod = @import("session.zig");
const transport = @import("transport.zig");
const protocol = @import("protocol.zig");
const cancel_mod = @import("../cancel.zig");

pub const protocol_version: u32 = 1;
const io_buffer_bytes = 8192;

pub const Config = struct {
    workspace_root: []const u8,
    socket_path: []const u8,
    server: lsp.Config = .{},
    frame_limits: transport.Limits = .{},
    max_queue: usize = 64,
    max_connections: usize = 16,
    kernel_backlog: u31 = 16,
};

pub const Stats = struct {
    connections: usize,
    queued: usize,
    completed: usize,
    rejected: usize,
};

const Job = struct {
    connection: *Connection,
    payload: []u8,
    token: cancel_mod.Cancellation,
};

const Connection = struct {
    daemon: *Daemon,
    stream: std.Io.net.Stream,
    session: session_mod.Session,
    reader_thread: ?std.Thread = null,
    refs: std.atomic.Value(usize) = .init(2),
    write_mutex: std.Io.Mutex = .init,

    fn retain(self: *Connection) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Connection) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    fn destroy(self: *Connection) void {
        const daemon = self.daemon;
        self.session.deinit();
        self.stream.close(daemon.io);
        daemon.gpa.destroy(self);
    }

    fn sendFrame(self: *Connection, bytes: []const u8, limits: transport.Limits) void {
        const io = self.daemon.io;
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
        var buffer: [io_buffer_bytes]u8 = undefined;
        var writer = self.stream.writer(io, &buffer);
        transport.writeToWriter(&writer.interface, bytes, limits) catch return;
    }
};

pub const Daemon = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace_root: []const u8,
    socket_path: []const u8,
    config: Config,
    listener: std.Io.net.Server,
    cancel: cancel_mod.Cancel = .{},
    stop_flag: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    worker_thread: ?std.Thread = null,
    queue_mutex: std.Io.Mutex = .init,
    queue_cond: std.Io.Condition = .init,
    queue: std.ArrayListUnmanaged(Job) = .empty,
    completed: usize = 0,
    rejected: usize = 0,
    conn_mutex: std.Io.Mutex = .init,
    connections: std.ArrayListUnmanaged(*Connection) = .empty,
    active_connections: std.atomic.Value(usize) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) !Daemon {
        if (!std.Io.net.has_unix_sockets) return error.Unsupported;
        var temporary: std.heap.ArenaAllocator = .init(gpa);
        defer temporary.deinit();
        const cwd = try std.process.currentPathAlloc(io, temporary.allocator());
        const resolved_socket = try std.fs.path.resolveAlloc(gpa, &.{ cwd, config.socket_path });
        errdefer gpa.free(resolved_socket);
        if (resolved_socket.len > std.Io.net.UnixAddress.max_len) return error.NameTooLong;
        const resolved_workspace = try std.fs.path.resolveAlloc(gpa, &.{ cwd, config.workspace_root });
        errdefer gpa.free(resolved_workspace);

        const directory = std.Io.Dir.cwd();
        const parent = std.fs.path.dirname(resolved_socket) orelse cwd;
        _ = directory.createDirPathStatus(io, parent, privateDirectoryPermissions()) catch |err| return err;
        if (directory.statFile(io, resolved_socket, .{})) |stat| {
            if (stat.kind != .unix_domain_socket) return error.SocketPathOccupied;
            const address = try std.Io.net.UnixAddress.init(resolved_socket);
            if (address.connect(io)) |active| {
                active.close(io);
                return error.AddressInUse;
            } else |err| switch (err) {
                error.ConnectionRefused, error.FileNotFound => {
                    directory.deleteFile(io, resolved_socket) catch |delete_err| return delete_err;
                },
                else => return err,
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const address = try std.Io.net.UnixAddress.init(resolved_socket);
        var listener = try address.listen(io, .{ .kernel_backlog = config.kernel_backlog });
        errdefer listener.deinit(io);
        errdefer directory.deleteFile(io, resolved_socket) catch {};
        directory.setFilePermissions(io, resolved_socket, privateSocketPermissions(), .{}) catch |err| return err;
        return .{
            .gpa = gpa,
            .io = io,
            .workspace_root = resolved_workspace,
            .socket_path = resolved_socket,
            .config = config,
            .listener = listener,
        };
    }

    pub fn start(self: *Daemon) !void {
        if (self.accept_thread != null) return error.AlreadyStarted;
        if (self.stop_flag.load(.acquire)) return error.Stopped;
        self.accept_thread = try std.Thread.spawn(.{}, acceptMain, .{self});
        errdefer {
            self.stopNow();
            self.accept_thread.?.join();
            self.accept_thread = null;
        }
        self.worker_thread = try std.Thread.spawn(.{}, workerMain, .{self});
    }

    pub fn stop(self: *Daemon) void {
        self.stopNow();
    }

    fn stopNow(self: *Daemon) void {
        if (self.stop_flag.swap(true, .acq_rel)) return;
        self.cancel.cancel();
        self.queue_mutex.lockUncancelable(self.io);
        self.queue_cond.broadcast(self.io);
        self.queue_mutex.unlock(self.io);
        if (std.Io.net.UnixAddress.init(self.socket_path)) |address| {
            if (address.connect(self.io)) |wake| {
                wake.close(self.io);
            } else |_| {}
        } else |_| {}
        self.conn_mutex.lockUncancelable(self.io);
        for (self.connections.items) |connection| connection.stream.shutdown(self.io, .both) catch {};
        self.conn_mutex.unlock(self.io);
    }

    pub fn deinit(self: *Daemon) void {
        self.stopNow();
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }
        self.conn_mutex.lockUncancelable(self.io);
        for (self.connections.items) |connection| connection.stream.shutdown(self.io, .both) catch {};
        self.conn_mutex.unlock(self.io);
        if (self.worker_thread) |thread| {
            thread.join();
            self.worker_thread = null;
        }
        for (self.connections.items) |connection| {
            if (connection.reader_thread) |thread| thread.join();
        }
        for (self.connections.items) |connection| connection.release();
        self.connections.deinit(self.gpa);
        self.queue.deinit(self.gpa);
        self.listener.deinit(self.io);
        std.Io.Dir.cwd().deleteFile(self.io, self.socket_path) catch {};
        self.gpa.free(self.socket_path);
        self.gpa.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn stats(self: *Daemon) Stats {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        return .{
            .connections = self.active_connections.load(.acquire),
            .queued = self.queue.items.len,
            .completed = self.completed,
            .rejected = self.rejected,
        };
    }

    fn acceptMain(self: *Daemon) void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch break;
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.acceptConnection(stream);
        }
    }

    fn acceptConnection(self: *Daemon, stream: std.Io.net.Stream) void {
        var server_config = self.config.server;
        server_config.supported_protocol_version = protocol_version;
        var session = session_mod.Session.init(self.gpa, self.io, self.workspace_root, server_config) catch {
            stream.close(self.io);
            return;
        };
        const connection = self.gpa.create(Connection) catch {
            session.deinit();
            stream.close(self.io);
            return;
        };
        connection.* = .{
            .daemon = self,
            .stream = stream,
            .session = session,
        };
        self.conn_mutex.lockUncancelable(self.io);
        if (self.stop_flag.load(.acquire) or self.connections.items.len >= self.config.max_connections) {
            self.conn_mutex.unlock(self.io);
            connection.session.deinit();
            connection.stream.close(self.io);
            self.gpa.destroy(connection);
            return;
        }
        self.connections.append(self.gpa, connection) catch {
            self.conn_mutex.unlock(self.io);
            connection.session.deinit();
            connection.stream.close(self.io);
            self.gpa.destroy(connection);
            return;
        };
        _ = self.active_connections.fetchAdd(1, .monotonic);
        self.conn_mutex.unlock(self.io);

        const thread = std.Thread.spawn(.{}, connectionMain, .{connection}) catch {
            self.conn_mutex.lockUncancelable(self.io);
            for (self.connections.items, 0..) |item, index| {
                if (item == connection) {
                    _ = self.connections.orderedRemove(index);
                    break;
                }
            }
            _ = self.active_connections.fetchSub(1, .monotonic);
            self.conn_mutex.unlock(self.io);
            connection.session.deinit();
            connection.stream.close(self.io);
            self.gpa.destroy(connection);
            return;
        };
        connection.reader_thread = thread;
    }

    fn submit(self: *Daemon, connection: *Connection, payload: []const u8) !void {
        const token = self.cancel.handle();
        self.queue_mutex.lockUncancelable(self.io);
        if (self.stop_flag.load(.acquire)) {
            self.queue_mutex.unlock(self.io);
            return error.Stopped;
        }
        if (self.queue.items.len >= self.config.max_queue) {
            self.rejected += 1;
            self.queue_mutex.unlock(self.io);
            return error.QueueFull;
        }
        const owned = self.gpa.dupe(u8, payload) catch |err| {
            self.queue_mutex.unlock(self.io);
            return err;
        };
        connection.retain();
        self.queue.append(self.gpa, .{
            .connection = connection,
            .payload = owned,
            .token = token,
        }) catch |err| {
            self.queue_mutex.unlock(self.io);
            connection.release();
            self.gpa.free(owned);
            return err;
        };
        self.queue_cond.signal(self.io);
        self.queue_mutex.unlock(self.io);
    }

    fn workerMain(self: *Daemon) void {
        while (true) {
            self.queue_mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.stop_flag.load(.acquire)) {
                self.queue_cond.waitUncancelable(self.io, &self.queue_mutex);
            }
            const stopping = self.stop_flag.load(.acquire);
            if (self.queue.items.len == 0) {
                self.queue_mutex.unlock(self.io);
                if (stopping) return;
                continue;
            }
            const job = self.queue.orderedRemove(0);
            self.queue_mutex.unlock(self.io);
            if (stopping) {
                self.discardJob(job);
                continue;
            }
            self.processJob(job);
        }
    }

    fn processJob(self: *Daemon, job: Job) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const response = job.connection.session.handleMessage(arena.allocator(), job.payload, job.token) catch null;
        if (response) |bytes| job.connection.sendFrame(bytes, self.config.frame_limits);
        self.queue_mutex.lockUncancelable(self.io);
        self.completed += 1;
        self.queue_mutex.unlock(self.io);
        if (job.connection.session.isClosed()) {
            job.connection.stream.shutdown(self.io, .both) catch {};
        }
        self.gpa.free(job.payload);
        job.connection.release();
    }

    fn discardJob(self: *Daemon, job: Job) void {
        self.gpa.free(job.payload);
        job.connection.release();
    }
};

fn connectionMain(connection: *Connection) void {
    const daemon = connection.daemon;
    const io = daemon.io;
    var read_buffer: [io_buffer_bytes]u8 = undefined;
    var stream_reader = connection.stream.reader(io, &read_buffer);
    var arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer {
        arena.deinit();
        _ = daemon.active_connections.fetchSub(1, .monotonic);
        connection.release();
    }
    while (!daemon.stop_flag.load(.acquire)) {
        _ = arena.reset(.retain_capacity);
        const payload = transport.readFromReader(arena.allocator(), &stream_reader.interface, daemon.config.frame_limits, null) catch break;
        const message = payload orelse break;
        if (isCancelNotification(arena.allocator(), message)) {
            _ = connection.session.handleMessage(arena.allocator(), message, null) catch {};
            continue;
        }
        daemon.submit(connection, message) catch |err| switch (err) {
            error.QueueFull => {
                const response = encodeQueueFull(arena.allocator(), message) catch null;
                if (response) |bytes| connection.sendFrame(bytes, daemon.config.frame_limits);
            },
            error.Stopped => break,
            error.OutOfMemory => {
                const response = protocol.encodeError(arena.allocator(), null, -32603, "out of memory") catch null;
                if (response) |bytes| connection.sendFrame(bytes, daemon.config.frame_limits);
                break;
            },
        };
    }
}

fn isCancelNotification(arena: std.mem.Allocator, payload: []const u8) bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return false;
    if (parsed != .object) return false;
    const method_value = parsed.object.get("method") orelse return false;
    return switch (method_value) {
        .string => |method| std.mem.eql(u8, method, "$/cancelRequest"),
        else => false,
    };
}

fn encodeQueueFull(arena: std.mem.Allocator, payload: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch {
        return protocol.encodeError(arena, null, -32000, "request queue full");
    };
    const request_id = if (parsed == .object) parsed.object.get("id") else null;
    return protocol.encodeError(arena, request_id, -32000, "request queue full");
}

fn privateSocketPermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_file;
    return .fromMode(0o600);
}

fn privateDirectoryPermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_dir;
    return .fromMode(0o700);
}
