const std = @import("std");

pub const Keyword = enum(u32) {
    auto,
    @"break",
    case,
    char,
    @"const",
    @"continue",
    default,
    do,
    double,
    @"else",
    @"enum",
    @"extern",
    float,
    @"for",
    goto,
    @"if",
    @"inline",
    int,
    long,
    register,
    restrict,
    @"return",
    short,
    signed,
    sizeof,
    static,
    @"struct",
    @"switch",
    typedef,
    @"union",
    unsigned,
    void,
    @"volatile",
    @"while",
    _Alignas,
    _Alignof,
    _Atomic,
    _BitInt,
    _Bool,
    _Complex,
    _Generic,
    _Noreturn,
    _Static_assert,
    _Thread_local,
    alignas,
    alignof,
    bool,
    constexpr,
    false,
    nullptr,
    static_assert,
    thread_local,
    true,
    typeof,
    typeof_unqual,
    @"asm",
    __asm__,
    __attribute__,
    __extension__,
    __inline__,
    __int128,
    __restrict,
    __typeof__,
    __volatile__,
    __alignof,
    __alignof__,
    __asm,
    __attribute,
    __auto_type,
    __builtin_offsetof,
    __builtin_types_compatible_p,
    __builtin_va_arg,
    __complex__,
    __const,
    __const__,
    __imag__,
    __inline,
    __label__,
    __real__,
    __restrict__,
    __signed,
    __signed__,
    __thread,
    __typeof,
    __volatile,
};

pub const Id = enum(u32) {
    _,

    // NOTE: which of these are reserved depends on the language standard, which is for the parser to decide.
    pub fn keyword(self: Id) ?Keyword {
        const index = @backingInt(self);
        if (index >= std.enums.values(Keyword).len) return null;
        return @fromBackingInt(@intCast(index));
    }
};

// TODO: a universal character name and the UTF-8 bytes it stands for must intern to one identifier.
pub const Identifiers = struct {
    names: std.StringArrayHashMapUnmanaged(void) = .empty,
    storage: std.heap.ArenaAllocator.State = .{},

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Identifiers {
        var self: Identifiers = .{};
        errdefer self.deinit(gpa);
        for (std.enums.values(Keyword)) |keyword| {
            try self.names.put(gpa, @tagName(keyword), {});
        }
        return self;
    }

    pub fn deinit(self: *Identifiers, gpa: std.mem.Allocator) void {
        self.names.deinit(gpa);
        self.storage.promote(gpa).deinit();
        self.* = undefined;
    }

    // NOTE: `spelling` is copied, so the source it points into may go away.
    pub fn intern(self: *Identifiers, gpa: std.mem.Allocator, spelling: []const u8) std.mem.Allocator.Error!Id {
        const entry = try self.names.getOrPut(gpa, spelling);
        if (!entry.found_existing) {
            errdefer _ = self.names.pop();
            var arena = self.storage.promote(gpa);
            defer self.storage = arena.state;
            entry.key_ptr.* = try arena.allocator().dupe(u8, spelling);
        }
        return @fromBackingInt(@intCast(entry.index));
    }

    pub fn name(self: *const Identifiers, id: Id) []const u8 {
        return self.names.keys()[@backingInt(id)];
    }
};
