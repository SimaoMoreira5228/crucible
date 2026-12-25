const std = @import("std");
const Token = @import("token.zig").Token;
const Id = @import("../lex/identifiers.zig").Id;

pub const Builtin = enum {
    none,
    line,
    file,
    counter,
    date,
    time,
};

pub const Macro = struct {
    body: []const Token = &.{},
    // NOTE: a variadic macro's last parameter takes the rest of the arguments.
    parameters: []const Id = &.{},
    function_like: bool = false,
    variadic: bool = false,
    builtin: Builtin = .none,
    // NOTE: true while the macro's own replacement is being rescanned.
    disabled: bool = false,

    pub fn parameterIndex(self: Macro, token: Token) ?usize {
        if (token.kind != .identifier) return null;
        return std.mem.findScalar(Id, self.parameters, token.id);
    }
};

pub const Table = struct {
    entries: std.ArrayList(?*Macro) = .empty,

    pub fn get(self: *const Table, id: Id) ?*Macro {
        const index = @backingInt(id);
        return if (index < self.entries.items.len) self.entries.items[index] else null;
    }

    pub fn put(self: *Table, arena: std.mem.Allocator, id: Id, macro: ?*Macro) !void {
        const index = @backingInt(id);
        if (index >= self.entries.items.len) {
            try self.entries.appendNTimes(arena, null, index + 1 - self.entries.items.len);
        }
        self.entries.items[index] = macro;
    }
};
