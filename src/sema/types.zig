const std = @import("std");

pub const Id = u32;
const NameId = @import("../lex/identifiers.zig").Id;

pub const CallingConvention = enum {
    c,
    preserve_none,
    preserve_most,
    custom,
};

pub const Kind = enum {
    void,
    boolean,
    integer,
    pointer,
    array,
    function,
    record,
    floating,
    // NOTE: a GNU vector: `count` lanes of `child`.
    vector,
    // NOTE: two floating parts of `bits / 2` each. Only declarations are supported.
    complex,
};

pub const const_qualifier: u8 = 1;
pub const volatile_qualifier: u8 = 2;
pub const restrict_qualifier: u8 = 4;
pub const secret_qualifier: u8 = 8;

pub const Field = struct {
    // NOTE: null for an anonymous struct or union, whose members are looked up as if they were here.
    name: ?NameId,
    type: Id,
    offset: u64,
    // NOTE: set for a bit field, which starts `shift` bits into the byte at `offset`.
    bits: ?Bits = null,
    written: u32 = 0,
};

pub const Bits = struct {
    shift: u3,
    width: u8,
};

// NOTE: the bytes an unnamed bit field takes, which gcc still passes as an integer.
pub const Span = struct {
    offset: u64,
    bytes: u8,
};

pub const Record = struct {
    is_union: bool,
    tag: ?NameId = null,
    complete: bool = false,
    fields: []const Field = &.{},
    unnamed_bits: []const Span = &.{},
    size: u64 = 0,
    alignment: u32 = 1,
    // NOTE: how INGOT knows it, made on the first use by value.
    layout: ?*const anyopaque = null,
    // NOTE: a parameter of this union type takes, and is passed as, any of its members.
    transparent: bool = false,
    // NOTE: its members can be used to reach an object of any type.
    may_alias: bool = false,
};

pub const Type = struct {
    kind: Kind,
    bits: u16 = 0,
    signed: bool = false,
    qualifiers: u8 = 0,
    unqualified: ?Id = null,
    enum_identity: ?Id = null,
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
    // NOTE: what an `aligned` typedef or an over-aligned declaration asks for.
    over_aligned: u32 = 0,
    // NOTE: declared `may_alias`, so it can be used to reach an object of any type.
    may_alias: bool = false,
    bounds: ?u64 = null,
    // NOTE: a pointer represented as an INGOT `ref` with collector stack maps.
    gc_ref: bool = false,
    variadic: bool = false,
    // NOTE: `__float128`, the quadruple format, which is not supported.
    quad: bool = false,
    // NOTE: a function declared with `()`, whose calls are not checked.
    unprototyped: bool = false,
    convention: CallingConvention = .c,
    convention_name: ?[]const u8 = null,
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
pub const float128: Id = 18;
pub const complex_float: Id = 19;
pub const complex_double: Id = 20;
pub const complex_long_double: Id = 21;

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
    // NOTE: `long double`, which on x86-64 is x87 extended in 16 bytes.
    .{ .kind = .floating, .bits = 128, .signed = true },
    .{ .kind = .integer, .bits = 128, .signed = true },
    .{ .kind = .integer, .bits = 128 },
    .{ .kind = .floating, .bits = 128, .signed = true, .quad = true },
    .{ .kind = .complex, .bits = 64 },
    .{ .kind = .complex, .bits = 128 },
    .{ .kind = .complex, .bits = 256 },
};

pub fn sameConvention(a: Type, b: Type) bool {
    if (a.convention != b.convention) return false;
    if (a.convention != .custom) return true;
    const left = a.convention_name orelse return false;
    const right = b.convention_name orelse return false;
    return std.mem.eql(u8, left, right);
}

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

    pub fn hasConstSubobject(self: *const Table, id: Id) bool {
        const value = self.get(id);
        if (value.qualifiers & const_qualifier != 0) return true;
        switch (value.kind) {
            .array => return self.hasConstSubobject(value.child),
            .record => {
                const record = value.record orelse return false;
                for (record.fields) |field| {
                    if (self.hasConstSubobject(field.type)) return true;
                }
            },
            else => {},
        }
        return false;
    }

    // NOTE: an array is as constant as its elements are.
    pub fn isReadOnly(self: *const Table, id: Id) bool {
        var value = self.get(id);
        while (value.kind == .array) value = self.get(value.child);
        return value.qualifiers & (const_qualifier | volatile_qualifier) == const_qualifier;
    }

    pub fn add(self: *Table, arena: std.mem.Allocator, value: Type) !Id {
        try self.entries.append(arena, value);
        return @intCast(self.entries.items.len - 1);
    }

    pub fn pointer(self: *Table, arena: std.mem.Allocator, child: Id) !Id {
        return self.add(arena, .{ .kind = .pointer, .bits = 64, .child = child });
    }

    pub fn qualified(self: *Table, arena: std.mem.Allocator, id: Id, qualifiers: u8) !Id {
        if (qualifiers == 0) return id;
        var value = self.get(id);
        value.qualifiers |= qualifiers;
        value.unqualified = self.plain(id);
        return self.add(arena, value);
    }

    pub fn enumeration(
        self: *Table,
        arena: std.mem.Allocator,
        base: Id,
        identity: ?Id,
    ) !Id {
        const underlying = self.get(base);
        const enumeration_id = try self.add(arena, .{
            .kind = .integer,
            .bits = underlying.bits,
            .signed = underlying.signed,
            .enum_identity = identity,
        });
        if (identity == null) self.entries.items[enumeration_id].enum_identity = enumeration_id;
        return enumeration_id;
    }

    pub fn same(self: *const Table, a: Id, b: Id) bool {
        if (a == b) return true;
        const x = self.get(a);
        const y = self.get(b);
        if (x.qualifiers != y.qualifiers) return false;
        if (x.atomic != null or y.atomic != null) {
            if (x.atomic) |atomic| return if (y.atomic) |other| self.same(atomic, other) else false;
            return false;
        }
        if (x.kind != y.kind) return false;
        return switch (x.kind) {
            .void, .boolean, .floating, .complex => self.unqualifiedId(a) == self.unqualifiedId(b),
            .integer => if (x.enum_identity != null or y.enum_identity != null)
                x.enum_identity == y.enum_identity
            else
                self.unqualifiedId(a) == self.unqualifiedId(b),
            .record => x.record == y.record,
            .pointer => x.gc_ref == y.gc_ref and self.same(x.child, y.child),
            // NOTE: an array of unknown length is compatible with any length.
            .array => (x.count == null or y.count == null or x.count.? == y.count.?) and self.same(x.child, y.child),
            .vector => x.count.? == y.count.? and self.same(x.child, y.child),
            .function => {
                if (!sameConvention(x, y)) return false;
                if (x.parameters.len != y.parameters.len or !self.same(x.child, y.child)) return false;
                for (x.parameters, y.parameters) |p, q| {
                    if (!self.same(self.plain(p), self.plain(q))) return false;
                }
                return true;
            },
        };
    }

    fn unqualifiedId(self: *const Table, id: Id) Id {
        return self.get(id).unqualified orelse id;
    }

    pub fn atomicOf(self: *Table, arena: std.mem.Allocator, id: Id) !Id {
        var value = self.get(id);
        if (value.atomic != null) return id;
        value.atomic = id;
        return self.add(arena, value);
    }

    // NOTE: the type of a value read from an object of type `id`.
    pub fn plain(self: *const Table, id: Id) Id {
        const value = self.get(id);
        if (value.atomic) |atomic| return self.plain(atomic);
        return value.unqualified orelse id;
    }

    pub fn aligned(self: *Table, arena: std.mem.Allocator, id: Id, over: u32) !Id {
        var value = self.get(id);
        value.over_aligned = over;
        // NOTE: the same type as the one it names, so pointers to the two stay compatible.
        value.unqualified = self.plain(id);
        return self.add(arena, value);
    }

    pub fn mayAlias(self: *Table, arena: std.mem.Allocator, id: Id) !Id {
        var value = self.get(id);
        value.may_alias = true;
        // NOTE: the same type as the one it names, so pointers to the two stay compatible.
        value.unqualified = self.plain(id);
        return self.add(arena, value);
    }

    pub fn withBounds(self: *Table, arena: std.mem.Allocator, id: Id, count: u64) !Id {
        var value = self.get(id);
        value.bounds = count;
        return self.add(arena, value);
    }

    pub fn withSecret(self: *Table, arena: std.mem.Allocator, id: Id) !Id {
        if (self.isSecret(id)) return id;
        var value = self.get(id);
        value.qualifiers |= secret_qualifier;
        value.unqualified = self.plain(id);
        return self.add(arena, value);
    }

    pub fn isSecret(self: *const Table, id: Id) bool {
        return self.get(id).qualifiers & secret_qualifier != 0;
    }

    pub fn withGcRef(self: *Table, arena: std.mem.Allocator, id: Id) !Id {
        var value = self.get(id);
        if (value.kind == .pointer) {
            if (value.gc_ref) return id;
            value.gc_ref = true;
            return self.add(arena, value);
        }
        if (value.kind == .array) {
            value.child = try self.withGcRef(arena, value.child);
            return self.add(arena, value);
        }
        return error.InvalidGcRef;
    }

    pub fn hasGcRef(self: *const Table, id: Id) bool {
        const value = self.get(id);
        return switch (value.kind) {
            .pointer => value.gc_ref,
            .array => self.hasGcRef(value.child),
            else => false,
        };
    }

    pub fn boundsOf(self: *const Table, id: Id) ?u64 {
        var current = id;
        while (true) {
            const value = self.get(current);
            if (value.bounds) |count| return count;
            if (value.atomic) |atomic| {
                current = atomic;
                continue;
            }
            if (value.unqualified) |unqualified| {
                current = unqualified;
                continue;
            }
            return null;
        }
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

    pub fn isVolatile(self: *const Table, id: Id) bool {
        return self.get(id).qualifiers & volatile_qualifier != 0;
    }

    pub fn isAtomic(self: *const Table, id: Id) bool {
        return self.get(id).atomic != null;
    }

    // NOTE: null for an incomplete or function type, and `void` counts as one byte, as GNU C has it.
    pub fn size(self: *const Table, id: Id) ?u64 {
        const value = self.get(id);
        return switch (value.kind) {
            .void => 1,
            .boolean, .integer, .pointer, .floating, .complex => value.bits / 8,
            .array => std.math.mul(u64, value.count orelse return null, self.size(value.child) orelse return null) catch null,
            .function => null,
            .vector => value.count.? * self.size(value.child).?,
            .record => if (value.record.?.complete) value.record.?.size else null,
        };
    }

    pub fn alignment(self: *const Table, id: Id) u32 {
        const value = self.get(id);
        if (value.over_aligned != 0) return value.over_aligned;
        if (value.kind == .array) return self.alignment(value.child);
        if (value.kind == .record) return value.record.?.alignment;
        if (value.kind == .complex) return value.bits / 16;
        return @intCast(self.size(id) orelse 1);
    }

    pub fn promote(self: *const Table, id: Id) Id {
        const value = self.get(id);
        if (!self.isInteger(id) or value.bits >= 32) return id;
        return int_type;
    }

    fn partBits(self: *const Table, id: Id) u16 {
        const value = self.get(id);
        return switch (value.kind) {
            .complex => value.bits / 2,
            .floating => value.bits,
            else => 0,
        };
    }

    pub fn common(self: *const Table, a: Id, b: Id) Id {
        if (self.get(a).kind == .complex or self.get(b).kind == .complex) {
            const part = @max(self.partBits(a), self.partBits(b));
            return if (part <= 32) complex_float else if (part <= 64) complex_double else complex_long_double;
        }
        if (self.isFloating(a) or self.isFloating(b)) {
            if (!self.isFloating(a)) return b;
            if (!self.isFloating(b)) return a;
            // NOTE: a qualified type has a later identity, so the ids do not give the rank.
            const first = self.plain(a);
            const second = self.plain(b);
            const x = self.get(first);
            const y = self.get(second);
            if (x.bits != y.bits) return if (x.bits > y.bits) first else second;
            return @max(first, second);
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

test "qualified and enumerated types keep their identities" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var table = try Table.init(allocator);

    const const_int = try table.qualified(allocator, int_type, const_qualifier);
    try std.testing.expect(!table.same(const_int, int_type));
    try std.testing.expectEqual(int_type, table.plain(const_int));

    const pointer_to_const = try table.pointer(allocator, const_int);
    const pointer_to_int = try table.pointer(allocator, int_type);
    try std.testing.expect(!table.same(pointer_to_const, pointer_to_int));

    const const_pointer = try table.qualified(allocator, pointer_to_int, const_qualifier);
    try std.testing.expect(table.same(table.plain(const_pointer), pointer_to_int));

    const first_enum = try table.enumeration(allocator, unsigned_int, null);
    const second_enum = try table.enumeration(allocator, unsigned_int, null);
    try std.testing.expect(!table.same(first_enum, second_enum));

    const first_identity = table.get(first_enum).enum_identity;
    const completed_enum = try table.enumeration(allocator, int_type, first_identity);
    try std.testing.expect(table.same(first_enum, completed_enum));
    try std.testing.expect(!table.same(first_enum, unsigned_int));
}
