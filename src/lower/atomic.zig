const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");
const expression = @import("expression.zig");
const operator = @import("operator.zig");
const control = @import("control.zig");
const conversion = @import("convert.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;
const Place = context.Place;

const sequential = c.IG_ORDERING_SEQ_CST;

// NOTE: what can be read and written atomically here: an object of `type` at `address`.
const Target = struct {
    address: *c.ig_value,
    type: types.Id,
};

fn check(ctx: *Context, node: u32, kind: types.Id) Error!void {
    const found = ctx.types.get(kind);
    const size = ctx.types.size(kind) orelse 0;
    if ((found.kind != .integer and found.kind != .boolean and found.kind != .pointer) or size > 8) {
        return ctx.fail(node, "atomic access to this type is not supported");
    }
}

pub fn load(ctx: *Context, node: u32, address: *c.ig_value, kind: types.Id, order: c.ig_ordering) Error!Value {
    try check(ctx, node, kind);
    const ty = try ctx.irType(node, kind);
    const b = ctx.function.?.builder;
    return .{ .type = kind, .value = try ctx.check(node, c.ig_atomic_load(b, ty, address, order, 0)) };
}

pub fn store(ctx: *Context, node: u32, address: *c.ig_value, value: Value, order: c.ig_ordering) Error!void {
    try check(ctx, node, value.type);
    const b = ctx.function.?.builder;
    _ = try ctx.check(node, c.ig_atomic_store(b, address, value.value, order, 0));
}

const Operation = struct {
    text: []const u8,
    rmw: c.ig_rmw_op,
};

// NOTE: the operators INGOT has a single instruction for, on integers.
const direct = [_]Operation{
    .{ .text = "+", .rmw = c.IG_RMW_ADD }, .{ .text = "-", .rmw = c.IG_RMW_SUB },
    .{ .text = "&", .rmw = c.IG_RMW_AND }, .{ .text = "|", .rmw = c.IG_RMW_OR },
    .{ .text = "^", .rmw = c.IG_RMW_XOR },
};

pub const Updated = struct {
    old: Value,
    new: Value,
};

fn combine(ctx: *Context, node: u32, target: Target, text: []const u8, old: Value, right: Value) Error!Value {
    return conversion.convert(ctx, node, try operator.apply(ctx, node, text, old, right), target.type);
}

// NOTE: replaces the object with `old text right` in one step, as `+=` and `++` on an atomic object do.
fn update(ctx: *Context, node: u32, target: Target, text: []const u8, right: Value) Error!Updated {
    try check(ctx, node, target.type);
    const b = ctx.function.?.builder;
    const found = ctx.types.get(target.type);
    if (found.kind == .integer) {
        for (direct) |operation| {
            if (!std.mem.eql(u8, operation.text, text)) continue;
            const operand = try conversion.convert(ctx, node, right, target.type);
            const value = try ctx.check(node, c.ig_atomic_rmw(b, operation.rmw, target.address, operand.value, sequential, 0));
            const old = Value{ .type = target.type, .value = value };
            return .{ .old = old, .new = try combine(ctx, node, target, text, old, operand) };
        }
    }

    // NOTE: anything else is computed from what was read and stored only if that has not changed, else retried.
    const ty = try ctx.irType(node, target.type);
    const seen = try ctx.check(node, c.ig_builder_var(b, ty));
    const first = try load(ctx, node, target.address, target.type, sequential);
    try ctx.succeed(node, c.ig_builder_def(b, seen, first.value));
    const retry = try control.newBlock(ctx, node);
    const done = try control.newBlock(ctx, node);
    try control.jump(ctx, node, retry);

    control.at(ctx, retry);
    const old = Value{ .type = target.type, .value = try ctx.check(node, c.ig_builder_use(b, seen)) };
    const new = try combine(ctx, node, target, text, old, right);
    const now = try ctx.check(node, c.ig_atomic_cmpxchg(b, target.address, old.value, new.value, sequential, sequential, 0));
    try ctx.succeed(node, c.ig_builder_def(b, seen, now));
    const same = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_EQ, now, old.value));
    try control.branch(ctx, node, same, done, retry);

    control.at(ctx, done);
    return .{ .old = old, .new = new };
}

pub fn assign(ctx: *Context, node: u32, place: Place, plain: types.Id, text: []const u8, right: Value) Error!Updated {
    const target = Target{ .address = place.target.address, .type = plain };
    return update(ctx, node, target, text, right);
}

// NOTE: the C11 orders in gcc's numbering, of which `consume` is treated as `acquire`.
fn ordering(ctx: *Context, node: u32) Error!c.ig_ordering {
    const orders = [_]c.ig_ordering{
        c.IG_ORDERING_RELAXED, c.IG_ORDERING_ACQUIRE, c.IG_ORDERING_ACQUIRE,
        c.IG_ORDERING_RELEASE, c.IG_ORDERING_ACQ_REL, sequential,
    };
    const found = constant.evaluate(ctx, node) catch |err| switch (err) {
        error.CompileFailed => return sequential,
        else => return err,
    };
    if (found.value < 0 or found.value >= orders.len) return ctx.fail(node, "invalid memory order");
    return orders[@intCast(found.value)];
}

fn loading(ctx: *Context, node: u32, order: c.ig_ordering) Error!c.ig_ordering {
    return switch (order) {
        c.IG_ORDERING_RELEASE, c.IG_ORDERING_ACQ_REL => ctx.fail(node, "invalid memory order for atomic load"),
        else => order,
    };
}

fn storing(ctx: *Context, node: u32, order: c.ig_ordering) Error!c.ig_ordering {
    return switch (order) {
        c.IG_ORDERING_ACQUIRE, c.IG_ORDERING_ACQ_REL => ctx.fail(node, "invalid memory order for atomic store"),
        else => order,
    };
}

fn failureOrdering(
    ctx: *Context,
    node: u32,
    success: c.ig_ordering,
    failure: c.ig_ordering,
) Error!c.ig_ordering {
    const valid = switch (failure) {
        c.IG_ORDERING_RELAXED => true,
        c.IG_ORDERING_ACQUIRE => success == c.IG_ORDERING_ACQUIRE or
            success == c.IG_ORDERING_ACQ_REL or success == sequential,
        c.IG_ORDERING_SEQ_CST => success == sequential,
        c.IG_ORDERING_RELEASE, c.IG_ORDERING_ACQ_REL => false,
        else => false,
    };
    if (!valid) return ctx.fail(node, "invalid failure memory order for atomic compare-exchange");
    return failure;
}

fn pointee(ctx: *Context, node: u32, argument: u32) Error!Target {
    const value = try expression.rvalue(ctx, argument);
    const pointer = ctx.types.get(value.type);
    if (pointer.kind != .pointer) return ctx.fail(node, "not a pointer");
    if (ctx.isExtended(pointer.child)) return ctx.fail(node, "an atomic long double is not supported yet");
    return .{ .address = value.value.?, .type = ctx.types.plain(pointer.child) };
}

fn converted(ctx: *Context, node: u32, argument: u32, kind: types.Id) Error!Value {
    return conversion.convert(ctx, node, try expression.rvalue(ctx, argument), kind);
}

fn pointed(ctx: *Context, node: u32, target: Target) Error!Value {
    return expression.read(ctx, node, .{ .type = target.type, .target = .{ .address = target.address } });
}

fn put(ctx: *Context, node: u32, target: Target, value: Value) Error!void {
    _ = try expression.write(ctx, node, .{ .type = target.type, .target = .{ .address = target.address } }, value);
}

const Swapped = struct {
    found: Value,
    succeeded: Value,
};

fn swap(
    ctx: *Context,
    node: u32,
    target: Target,
    expected: Value,
    desired: Value,
    success: c.ig_ordering,
    failure: c.ig_ordering,
) Error!Swapped {
    try check(ctx, node, target.type);
    const b = ctx.function.?.builder;
    const found = try ctx.check(
        node,
        c.ig_atomic_cmpxchg(b, target.address, expected.value, desired.value, success, failure, 0),
    );
    const same = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_EQ, found, expected.value));
    const flag = try ctx.check(node, c.ig_zext(b, same, try ctx.irType(node, types.bool_type)));
    return .{ .found = .{ .type = target.type, .value = found }, .succeeded = .{ .type = types.bool_type, .value = flag } };
}

fn exchange(ctx: *Context, node: u32, target: Target, value: Value, order: c.ig_ordering) Error!Value {
    try check(ctx, node, target.type);
    const b = ctx.function.?.builder;
    const old = try ctx.check(node, c.ig_atomic_rmw(b, c.IG_RMW_XCHG, target.address, value.value, order, 0));
    return .{ .type = target.type, .value = old };
}

const Named = struct {
    name: []const u8,
    text: []const u8,
};

const fetched = [_]Named{
    .{ .name = "add", .text = "+" }, .{ .name = "sub", .text = "-" }, .{ .name = "and", .text = "&" },
    .{ .name = "or", .text = "|" },  .{ .name = "xor", .text = "^" },
};

// NOTE: `__atomic_fetch_add`, `__atomic_add_fetch`, `__sync_fetch_and_add`, `__sync_add_and_fetch` and the like.
fn fetch(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    for (fetched) |operation| {
        var buffers: [4][32]u8 = undefined;
        const patterns = [_]struct { []const u8, bool }{
            .{ std.fmt.bufPrint(&buffers[0], "__atomic_fetch_{s}", .{operation.name}) catch unreachable, false },
            .{ std.fmt.bufPrint(&buffers[1], "__atomic_{s}_fetch", .{operation.name}) catch unreachable, true },
            .{ std.fmt.bufPrint(&buffers[2], "__sync_fetch_and_{s}", .{operation.name}) catch unreachable, false },
            .{ std.fmt.bufPrint(&buffers[3], "__sync_{s}_and_fetch", .{operation.name}) catch unreachable, true },
        };
        for (patterns) |pattern| {
            if (!std.mem.eql(u8, name, pattern[0])) continue;
            if (arguments.len < 2) return ctx.fail(node, "wrong number of arguments");
            const target = try pointee(ctx, node, arguments[0]);
            if (ctx.types.get(target.type).kind == .pointer) {
                const adding = std.mem.eql(u8, operation.text, "+");
                const subtracting = std.mem.eql(u8, operation.text, "-");
                if (!adding and !subtracting) {
                    return ctx.fail(node, "atomic pointer operation is not supported");
                }
                const raw = try expression.rvalue(ctx, arguments[1]);
                if (!ctx.types.isInteger(raw.type)) {
                    return ctx.fail(node, "atomic pointer offset must be an integer");
                }
                const offset = try conversion.convert(ctx, node, raw, types.unsigned_long);
                const bytes = Target{ .address = target.address, .type = types.unsigned_long };
                const result = try update(ctx, node, bytes, operation.text, offset);
                const selected = if (pattern[1]) result.new else result.old;
                return try conversion.convert(ctx, node, selected, target.type);
            }
            const right = try converted(ctx, node, arguments[1], target.type);
            const result = try update(ctx, node, target, operation.text, right);
            return if (pattern[1]) result.new else result.old;
        }
    }
    return null;
}

// NOTE: null when the name is not one of gcc's atomic builtins.
pub fn builtin(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    if (!std.mem.startsWith(u8, name, "__atomic_") and !std.mem.startsWith(u8, name, "__sync_")) return null;
    const eql = std.mem.eql;
    const b = ctx.function.?.builder;
    const none = Value{ .type = types.void_type };
    const count = arguments.len;

    if (try fetch(ctx, node, name, arguments)) |result| return result;
    if (eql(u8, name, "__sync_synchronize")) {
        _ = try ctx.check(node, c.ig_fence(b, sequential));
        return none;
    }
    if (eql(u8, name, "__atomic_thread_fence") and count == 1) {
        const order = try ordering(ctx, arguments[0]);
        if (order != c.IG_ORDERING_RELAXED) _ = try ctx.check(node, c.ig_fence(b, order));
        return none;
    }
    if (eql(u8, name, "__atomic_signal_fence") and count == 1) {
        // NOTE: a full fence orders more than a signal fence asks.
        _ = try ctx.check(node, c.ig_fence(b, sequential));
        return none;
    }
    if (count == 0) return null;
    // NOTE: these work on a byte, whatever the pointer is declared to point to.
    if (eql(u8, name, "__atomic_test_and_set") and count == 2) {
        const flag = Target{ .address = (try pointee(ctx, node, arguments[0])).address, .type = types.unsigned_char };
        const set = try conversion.convert(ctx, node, try expression.integer(ctx, node, types.int_type, 1), flag.type);
        const old = try exchange(ctx, node, flag, set, try ordering(ctx, arguments[1]));
        return try conversion.convert(ctx, node, old, types.bool_type);
    }
    if (eql(u8, name, "__atomic_clear") and count == 2) {
        const flag = Target{ .address = (try pointee(ctx, node, arguments[0])).address, .type = types.unsigned_char };
        const zero = try conversion.convert(ctx, node, try expression.integer(ctx, node, types.int_type, 0), flag.type);
        try store(ctx, node, flag.address, zero, try storing(ctx, node, try ordering(ctx, arguments[1])));
        return none;
    }

    const target = try pointee(ctx, node, arguments[0]);
    if (eql(u8, name, "__atomic_load_n") and count == 2) {
        const order = try loading(ctx, node, try ordering(ctx, arguments[1]));
        return try load(ctx, node, target.address, target.type, order);
    }
    if (eql(u8, name, "__atomic_load") and count == 3) {
        const result = try pointee(ctx, node, arguments[1]);
        const order = try loading(ctx, node, try ordering(ctx, arguments[2]));
        try put(ctx, node, result, try load(ctx, node, target.address, target.type, order));
        return none;
    }
    if (eql(u8, name, "__atomic_store_n") and count == 3) {
        const value = try converted(ctx, node, arguments[1], target.type);
        try store(ctx, node, target.address, value, try storing(ctx, node, try ordering(ctx, arguments[2])));
        return none;
    }
    if (eql(u8, name, "__atomic_store") and count == 3) {
        const value = try pointed(ctx, node, try pointee(ctx, node, arguments[1]));
        try store(ctx, node, target.address, value, try storing(ctx, node, try ordering(ctx, arguments[2])));
        return none;
    }
    if (eql(u8, name, "__atomic_exchange_n") and count == 3) {
        const value = try converted(ctx, node, arguments[1], target.type);
        return try exchange(ctx, node, target, value, try ordering(ctx, arguments[2]));
    }
    if (eql(u8, name, "__atomic_exchange") and count == 4) {
        const value = try pointed(ctx, node, try pointee(ctx, node, arguments[1]));
        const result = try pointee(ctx, node, arguments[2]);
        try put(ctx, node, result, try exchange(ctx, node, target, value, try ordering(ctx, arguments[3])));
        return none;
    }
    const generic = eql(u8, name, "__atomic_compare_exchange");
    if ((generic or eql(u8, name, "__atomic_compare_exchange_n")) and count == 6) {
        const expected = try pointee(ctx, node, arguments[1]);
        const old = try pointed(ctx, node, expected);
        _ = try expression.rvalue(ctx, arguments[3]);
        const desired = if (generic)
            try pointed(ctx, node, try pointee(ctx, node, arguments[2]))
        else
            try converted(ctx, node, arguments[2], target.type);
        const success = try ordering(ctx, arguments[4]);
        const failure = try failureOrdering(ctx, node, success, try ordering(ctx, arguments[5]));
        const result = try swap(ctx, node, target, old, desired, success, failure);
        // NOTE: what was found replaces what was expected, which changes nothing when they were equal.
        try put(ctx, node, expected, result.found);
        return result.succeeded;
    }
    const boolean = eql(u8, name, "__sync_bool_compare_and_swap");
    if ((boolean or eql(u8, name, "__sync_val_compare_and_swap")) and count >= 3) {
        const old = try converted(ctx, node, arguments[1], target.type);
        const desired = try converted(ctx, node, arguments[2], target.type);
        const result = try swap(ctx, node, target, old, desired, sequential, sequential);
        return if (boolean) result.succeeded else result.found;
    }
    if (eql(u8, name, "__sync_lock_test_and_set") and count >= 2) {
        const value = try converted(ctx, node, arguments[1], target.type);
        return try exchange(ctx, node, target, value, c.IG_ORDERING_ACQUIRE);
    }
    if (eql(u8, name, "__sync_lock_release")) {
        const zero = try expression.integer(ctx, node, types.int_type, 0);
        const value = try conversion.convert(ctx, node, zero, target.type);
        try store(ctx, node, target.address, value, c.IG_ORDERING_RELEASE);
        return none;
    }
    return null;
}
