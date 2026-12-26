const std = @import("std");
const elf = @import("elf.zig");
const archive = @import("archive.zig");

pub const Input = union(enum) {
    object: []const u8,
    archive: []const u8,
};

const Defined = struct {
    weak: bool,
};

const State = struct {
    objects: std.ArrayList(elf.Object) = .empty,
    defined: std.StringHashMapUnmanaged(Defined) = .empty,
    required: std.StringHashMapUnmanaged(void) = .empty,
    required_order: std.ArrayList([]const u8) = .empty,
};

pub fn select(
    arena: std.mem.Allocator,
    inputs: []const Input,
    runtime_symbol: []const u8,
) ![]elf.Object {
    if (inputs.len == 0) return error.InvalidObject;
    var state = State{};
    try require(arena, &state, runtime_symbol);
    for (inputs) |input| {
        switch (input) {
            .object => |bytes| {
                const object = try elf.parse(arena, bytes);
                try addObject(arena, &state, object);
            },
            .archive => |bytes| {
                const parsed = try archive.parse(arena, bytes);
                try selectArchive(arena, &state, &parsed);
            },
        }
    }
    if (state.objects.items.len == 0) return error.InvalidObject;
    return state.objects.toOwnedSlice(arena);
}

fn require(
    arena: std.mem.Allocator,
    state: *State,
    name: []const u8,
) !void {
    if (name.len == 0 or state.defined.contains(name) or state.required.contains(name)) return;
    try state.required.put(arena, name, {});
    try state.required_order.append(arena, name);
}

fn addObject(
    arena: std.mem.Allocator,
    state: *State,
    object: elf.Object,
) !void {
    for (object.symbols) |symbol| {
        if (symbol.bind == .local or symbol.name.len == 0) continue;
        switch (symbol.location) {
            .undefined => {
                if (symbol.bind == .weak) continue;
                try require(arena, state, symbol.name);
            },
            .dropped => {},
            .absolute, .section => {
                const weak = symbol.bind == .weak;
                if (state.defined.getPtr(symbol.name)) |existing| {
                    if (!existing.weak and !weak) return error.DuplicateSymbol;
                    if (existing.weak and !weak) existing.weak = false;
                } else {
                    try state.defined.put(arena, symbol.name, .{ .weak = weak });
                }
                _ = state.required.remove(symbol.name);
            },
        }
    }
    try state.objects.append(arena, object);
}

fn selectArchive(
    arena: std.mem.Allocator,
    state: *State,
    parsed: *const archive.Archive,
) !void {
    const selected = try arena.alloc(bool, parsed.members.len);
    @memset(selected, false);
    var queue: std.ArrayList([]const u8) = .empty;
    for (state.required_order.items) |name| {
        if (state.required.contains(name)) try queue.append(arena, name);
    }
    var cursor: usize = 0;
    while (cursor < queue.items.len) : (cursor += 1) {
        const name = queue.items[cursor];
        if (!state.required.contains(name)) continue;
        const candidates = parsed.membersForSymbol(name);
        for (candidates) |member_value| {
            const member_index: usize = member_value;
            if (selected[member_index]) continue;
            const member = parsed.members[member_index];
            const object = try elf.parse(arena, member.data);
            if (!definesSymbol(&object, name)) continue;
            selected[member_index] = true;
            const before = state.required_order.items.len;
            try addObject(arena, state, object);
            for (state.required_order.items[before..]) |added| {
                if (state.required.contains(added)) try queue.append(arena, added);
            }
            break;
        }
    }
}

fn definesSymbol(object: *const elf.Object, name: []const u8) bool {
    for (object.symbols) |symbol| {
        if (symbol.bind == .local or !std.mem.eql(u8, symbol.name, name)) continue;
        switch (symbol.location) {
            .undefined, .dropped => {},
            .absolute, .section => return true,
        }
    }
    return false;
}
