const std = @import("std");
const files = @import("../pp/files.zig");
const Token = @import("../pp/token.zig").Token;
const Identifiers = @import("identifiers.zig").Identifiers;

pub const schema_version: u16 = 1;

const Entry = struct {
    tokens: []const Token,
};

// NOTE: one cache belongs to one tokenizer schema and lexical mode; keys are the immutable file bytes.
pub const LexicalCache = struct {
    pub const Stats = struct {
        hits: usize,
        misses: usize,
        entries: usize,
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    mutex: std.Io.Mutex = .init,
    hits: usize = 0,
    misses: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) LexicalCache {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *LexicalCache) void {
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn bindTokens(
        self: *LexicalCache,
        arena: std.mem.Allocator,
        identifiers: *Identifiers,
        gpa: std.mem.Allocator,
        bytes: []const u8,
    ) ![]const Token {
        const raw = try self.acquire(bytes);
        return files.bindIdentifiers(arena, identifiers, gpa, raw);
    }

    fn acquire(self: *LexicalCache, bytes: []const u8) ![]const Token {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.entries.get(bytes)) |entry| {
            self.hits += 1;
            return entry.tokens;
        }

        const alloc = self.arena.allocator();
        const owned = try alloc.dupe(u8, bytes);
        const tokens = try files.tokenizeRaw(alloc, owned);
        try self.entries.put(self.gpa, owned, .{ .tokens = tokens });
        self.misses += 1;
        return tokens;
    }

    pub fn stats(self: *LexicalCache) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .entries = self.entries.count(),
        };
    }
};
