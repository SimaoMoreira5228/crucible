const std = @import("std");

pub const Id = u32;
const NameId = @import("../lex/identifiers.zig").Id;

pub const Kind = enum {
    void,
    boolean,
    integer,
    pointer,
    array,
    function,
    record,
    floating,
};

pub const Field = struct {
    // NOTE: null for an anonymous struct or union, whose members are looked up as if they were here.
    name: ?NameId,
    type: Id,
    offset: u64,
    // NOTE: set for a bit field, which starts `shift` bits into the byte at `offset`.
    bits: ?Bits = null,
};

pub const Bits = struct {
    shift: u3,
    width: u8,
};

pub const Record = struct {
    is_union: bool,
    complete: bool = false,
    fields: []const Field = &.{},
    size: u64 = 0,
    alignment: u32 = 1,
    // NOTE: how INGOT knows it, made on the first use by value.
    layout: ?*const anyopaque = null,
    // NOTE: a parameter of this union type takes, and is passed as, any of its members.
    transparent: bool = false,
};

pub const Type = struct {
    kind: Kind,
    bits: u16 = 0,
    signed: bool = false,
    // NOTE: what a pointer points to, what an array holds or what a function returns.
    child: Id = 0,
    // NOTE: null for an array whose length is not yet known.
    count: ?u64 = null,
    // NOTE: for a variable length array, the variable that holds its length.
    length: ?u32 = null,
    // NOTE: for an `_Atomic` type, the same type without it.
    atomic: ?Id = null,
    parameters: []const Id = &.{},
    record: ?*Record = null,
    // NOTE: what an `aligned` typedef asks for.
    over_aligned: u32 = 0,
    variadic: bool = false,
    // NOTE: a function declared with `()`, whose calls are not checked.
    unprototyped: bool = false,
};

pub const void_type: Id = 0;
pub const bool_type: Id = 1;
pub const char_type: Id = 2;
pub const signed_char: Id = 3;
pub const unsigned_char: Id = 4;
pub const short_type: Id = 5;
pub const unsigned_short: Id = 6;
pub const int_type: Id = 7;
pub const unsigned_int: Id = 8;
pub const long_type: Id = 9;
pub const unsigned_long: Id = 10;
pub const long_long: Id = 11;
pub const unsigned_long_long: Id = 12;
pub const float_type: Id = 13;
pub const double_type: Id = 14;
pub const long_double: Id = 15;
pub const int128: Id = 16;
pub const unsigned_int128: Id = 17;

// NOTE: the LP64 sizes, with a signed plain `char` as on x86-64.
const basic = [_]Type{
    .{ .kind = .void },
    .{ .kind = .boolean, .bits = 8 },
    .{ .kind = .integer, .bits = 8, .signed = true },
    .{ .kind = .integer, .bits = 8, .signed = true },
    .{ .kind = .integer, .bits = 8 },
    .{ .kind = .integer, .bits = 16, .signed = true },
    .{ .kind = .integer, .bits = 16 },
    .{ .kind = .integer, .bits = 32, .signed = true },
    .{ .kind = .integer, .bits = 32 },
    .{ .kind = .integer, .bits = 64, .signed = true },
    .{ .kind = .integer, .bits = 64 },
    .{ .kind = .integer, .bits = 64, .signed = true },
    .{ .kind = .integer, .bits = 64 },
    .{ .kind = .floating, .bits = 32, .signed = true },
    .{ .kind = .floating, .bits = 64, .signed = true },
    // NOTE: x87 extended, which may be declared but not used.
    .{ .kind = .floating, .bits = 128, .signed = true },
    .{ .kind = .integer, .bits = 128, .signed = true },
    .{ .kind = .integer, .bits = 128 },
};

pub const Table = struct {
    entries: std.ArrayList(Type) = .empty,

    pub fn init(arena: std.mem.Allocator) !Table {
        var self = Table{};
        try self.entries.appendSlice(arena, &basic);
        return self;
    }

    pub fn get(self: *const Table, id: Id) Type {
        return self.entries.items[id];
    }

    pub fn add(self: *Table, arena: std.mem.Allocator, value: Type) !Id {
        try self.entries.append(arena, value);
        return @intCast(self.entries.items.len - 1);
    }

    pub fn pointer(self: *Table, arena: std.mem.Allocator, child: Id) !Id {
        return self.add(arena, .{ .kind = .pointer, .bits = 64, .child = child });
    }

    // TODO: qualifiers and the identity of an enum are not kept, so `_Generic` cannot tell those apart.
    pub fn same(self: *const Table, a: Id, b: Id) bool {
        if (self.plain(a) == self.plain(b)) return true;
        const x = self.get(a);
        const y = self.get(b);
        if (x.kind != y.kind) return false;
        return switch (x.kind) {
            .record => x.record == y.record,
            .pointer => self.same(x.child, y.child),
            // NOTE: an array of unknown length is compatible with any length.
            .array => (x.count == null or y.count == null or x.count.? == y.count.?) and self.same(x.child, y.child),
            .function => {
                if (x.parameters.len != y.parameters.len or !self.same(x.child, y.child)) return false;
                for (x.parameters, y.parameters) |p, q| {
                    if (!self.same(p, q)) return false;
                }
                return true;
            },
            else => false,
        };
    }

    pub fn atomicOf(self: *Table, arena: std.mem.Allocator, id: Id) !Id {
        var value = self.get(id);
        if (value.atomic != null) return id;
        value.atomic = id;
        return self.add(arena, value);
    }

    // NOTE: the type of a value read from an object of type `id`.
    pub fn plain(self: *const Table, id: Id) Id {
        return self.get(id).atomic orelse id;
    }

    pub fn aligned(self: *Table, arena: std.mem.Allocator, id: Id, over: u32) !Id {
        var value = self.get(id);
        value.over_aligned = over;
        return self.add(arena, value);
    }

    pub fn isInteger(self: *const Table, id: Id) bool {
        const kind = self.get(id).kind;
        return kind == .integer or kind == .boolean;
    }

    pub fn isFloating(self: *const Table, id: Id) bool {
        return self.get(id).kind == .floating;
    }

    pub fn isArithmetic(self: *const Table, id: Id) bool {
        return self.isInteger(id) or self.isFloating(id);
    }

    pub fn isScalar(self: *const Table, id: Id) bool {
        return self.isArithmetic(id) or self.get(id).kind == .pointer;
    }

    // NOTE: null for an incomplete or function type, and `void` counts as one byte, as GNU C has it.
    pub fn size(self: *const Table, id: Id) ?u64 {
        const value = self.get(id);
        return switch (value.kind) {
            .void => 1,
            .boolean, .integer, .pointer, .floating => value.bits / 8,
            .array => std.math.mul(u64, value.count orelse return null, self.size(value.child) orelse return null) catch null,
            .function => null,
            .record => if (value.record.?.complete) value.record.?.size else null,
        };
    }

    pub fn alignment(self: *const Table, id: Id) u32 {
        const value = self.get(id);
        if (value.over_aligned != 0) return value.over_aligned;
        if (value.kind == .array) return self.alignment(value.child);
        if (value.kind == .record) return value.record.?.alignment;
        return @intCast(self.size(id) orelse 1);
    }

    pub fn promote(self: *const Table, id: Id) Id {
        const value = self.get(id);
        if (!self.isInteger(id) or value.bits >= 32) return id;
        return int_type;
    }

    pub fn common(self: *const Table, a: Id, b: Id) Id {
        if (self.isFloating(a) or self.isFloating(b)) {
            if (!self.isFloating(a)) return b;
            if (!self.isFloating(b)) return a;
            return @max(a, b);
        }
        const left = self.promote(a);
        const right = self.promote(b);
        const x = self.get(left);
        const y = self.get(right);
        if (x.bits != y.bits) return if (x.bits > y.bits) left else right;
        if (x.signed == y.signed) return @max(left, right);
        return if (x.signed) right else left;
    }
};
