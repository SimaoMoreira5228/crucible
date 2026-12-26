const std = @import("std");
const lsp = @import("../lsp.zig");
const transport = @import("transport.zig");
const cancel_mod = @import("../cancel.zig");

pub const FrameOutcome = union(enum) {
    end,
    no_response,
    response: []const u8,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace_root: []u8,
    server: lsp.Server,
    closed: std.atomic.Value(bool) = .init(false),

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        workspace_root: []const u8,
        config: lsp.Config,
    ) !Session {
        var temporary: std.heap.ArenaAllocator = .init(gpa);
        defer temporary.deinit();
        const cwd = try std.process.currentPathAlloc(io, temporary.allocator());
        const resolved_root = try std.fs.path.resolveAlloc(gpa, &.{ cwd, workspace_root });
        errdefer gpa.free(resolved_root);
        var server_config = config;
        server_config.workspace_root = resolved_root;
        return .{
            .gpa = gpa,
            .io = io,
            .workspace_root = resolved_root,
            .server = lsp.Server.init(gpa, io, server_config),
        };
    }

    pub fn deinit(self: *Session) void {
        self.server.deinit();
        self.gpa.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn root(self: *const Session) []const u8 {
        return self.workspace_root;
    }

    pub fn isClosed(self: *const Session) bool {
        return self.closed.load(.acquire);
    }

    pub fn stats(self: *Session) lsp.Stats {
        return self.server.stats();
    }

    pub fn activeRequestCount(self: *Session) usize {
        return self.server.activeRequestCount();
    }

    pub fn handleMessage(
        self: *Session,
        arena: std.mem.Allocator,
        message: []const u8,
        cancel: ?cancel_mod.Cancellation,
    ) !?[]const u8 {
        if (self.closed.load(.acquire)) return null;
        const response = try self.server.handle(arena, message, cancel);
        if (self.server.isExited()) self.closed.store(true, .release);
        return response;
    }

    pub fn handleFrame(
        self: *Session,
        arena: std.mem.Allocator,
        reader: *transport.Reader,
        cancel: ?cancel_mod.Cancellation,
    ) !FrameOutcome {
        if (self.closed.load(.acquire)) return .end;
        const payload = (try reader.read(arena, cancel)) orelse return .end;
        const response = try self.handleMessage(arena, payload, cancel);
        if (response) |bytes| return .{ .response = bytes };
        return .no_response;
    }
};
