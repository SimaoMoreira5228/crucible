const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const x86_builtin = @import("x86_builtin.zig");
const vector = @import("vector.zig");

const Context = context.Context;
const Error = context.Error;
const Value = context.Value;

// NOTE: an index past the lanes of both vectors, which picks a lane of zeros.
const zeroed: i16 = -1;

// NOTE: the lanes of the result, numbered through the first vector and then the second.
const Picks = struct {
    lanes: [32]i16 = undefined,
    len: usize,
};

const Form = enum {
    dwords,
    low_words,
    high_words,
    two_floats,
    two_doubles,
    blend,
    align_bytes,
    bytes_left,
    bytes_right,
    permute_floats,
    permute_doubles,
    quads,
    halves,
    unpack_low,
    unpack_high,
    extract_half,
    insert_half,
    horizontal,
};

const Shuffle = struct {
    name: []const u8,
    form: Form,
    element: types.Id,
    bytes: u16,
    op: Horizontal = .add,
};

const Horizontal = enum { add, sub, add_saturated, sub_saturated, float_add, float_sub };

fn shuffles() []const Shuffle {
    const char = types.char_type;
    const short = types.short_type;
    const int = types.int_type;
    const long = types.long_long;
    const single = types.float_type;
    const double = types.double_type;
    return &.{
        .{ .name = "punpcklbw128", .form = .unpack_low, .element = char, .bytes = 16 },
        .{ .name = "punpckhbw128", .form = .unpack_high, .element = char, .bytes = 16 },
        .{ .name = "punpcklwd128", .form = .unpack_low, .element = short, .bytes = 16 },
        .{ .name = "punpckhwd128", .form = .unpack_high, .element = short, .bytes = 16 },
        .{ .name = "punpckldq128", .form = .unpack_low, .element = int, .bytes = 16 },
        .{ .name = "punpckhdq128", .form = .unpack_high, .element = int, .bytes = 16 },
        .{ .name = "punpcklqdq128", .form = .unpack_low, .element = long, .bytes = 16 },
        .{ .name = "punpckhqdq128", .form = .unpack_high, .element = long, .bytes = 16 },
        .{ .name = "unpcklps", .form = .unpack_low, .element = single, .bytes = 16 },
        .{ .name = "unpckhps", .form = .unpack_high, .element = single, .bytes = 16 },
        .{ .name = "unpcklpd", .form = .unpack_low, .element = double, .bytes = 16 },
        .{ .name = "unpckhpd", .form = .unpack_high, .element = double, .bytes = 16 },
        .{ .name = "pshufd", .form = .dwords, .element = int, .bytes = 16 },
        .{ .name = "pshufd256", .form = .dwords, .element = int, .bytes = 32 },
        .{ .name = "pshuflw", .form = .low_words, .element = short, .bytes = 16 },
        .{ .name = "pshuflw256", .form = .low_words, .element = short, .bytes = 32 },
        .{ .name = "pshufhw", .form = .high_words, .element = short, .bytes = 16 },
        .{ .name = "pshufhw256", .form = .high_words, .element = short, .bytes = 32 },
        .{ .name = "shufps", .form = .two_floats, .element = single, .bytes = 16 },
        .{ .name = "shufps256", .form = .two_floats, .element = single, .bytes = 32 },
        .{ .name = "shufpd", .form = .two_doubles, .element = double, .bytes = 16 },
        .{ .name = "shufpd256", .form = .two_doubles, .element = double, .bytes = 32 },
        .{ .name = "pblendw128", .form = .blend, .element = short, .bytes = 16 },
        .{ .name = "pblendw256", .form = .blend, .element = short, .bytes = 32 },
        .{ .name = "pblendd128", .form = .blend, .element = int, .bytes = 16 },
        .{ .name = "pblendd256", .form = .blend, .element = int, .bytes = 32 },
        .{ .name = "blendps", .form = .blend, .element = single, .bytes = 16 },
        .{ .name = "blendps256", .form = .blend, .element = single, .bytes = 32 },
        .{ .name = "blendpd", .form = .blend, .element = double, .bytes = 16 },
        .{ .name = "blendpd256", .form = .blend, .element = double, .bytes = 32 },
        .{ .name = "palignr128", .form = .align_bytes, .element = char, .bytes = 16 },
        .{ .name = "palignr256", .form = .align_bytes, .element = char, .bytes = 32 },
        .{ .name = "pslldqi128", .form = .bytes_left, .element = char, .bytes = 16 },
        .{ .name = "pslldqi256", .form = .bytes_left, .element = char, .bytes = 32 },
        .{ .name = "psrldqi128", .form = .bytes_right, .element = char, .bytes = 16 },
        .{ .name = "psrldqi256", .form = .bytes_right, .element = char, .bytes = 32 },
        .{ .name = "vpermilps", .form = .permute_floats, .element = single, .bytes = 16 },
        .{ .name = "vpermilps256", .form = .permute_floats, .element = single, .bytes = 32 },
        .{ .name = "vpermilpd", .form = .permute_doubles, .element = double, .bytes = 16 },
        .{ .name = "vpermilpd256", .form = .permute_doubles, .element = double, .bytes = 32 },
        .{ .name = "permdi256", .form = .quads, .element = long, .bytes = 32 },
        .{ .name = "permdf256", .form = .quads, .element = double, .bytes = 32 },
        .{ .name = "permti256", .form = .halves, .element = long, .bytes = 32 },
        .{ .name = "vperm2f128_si256", .form = .halves, .element = long, .bytes = 32 },
        .{ .name = "vperm2f128_ps256", .form = .halves, .element = long, .bytes = 32 },
        .{ .name = "vperm2f128_pd256", .form = .halves, .element = long, .bytes = 32 },
        .{ .name = "extract128i256", .form = .extract_half, .element = long, .bytes = 32 },
        .{ .name = "vextractf128_si256", .form = .extract_half, .element = long, .bytes = 32 },
        .{ .name = "vextractf128_ps256", .form = .extract_half, .element = long, .bytes = 32 },
        .{ .name = "vextractf128_pd256", .form = .extract_half, .element = long, .bytes = 32 },
        .{ .name = "insert128i256", .form = .insert_half, .element = long, .bytes = 32 },
        .{ .name = "vinsertf128_si256", .form = .insert_half, .element = long, .bytes = 32 },
        .{ .name = "vinsertf128_ps256", .form = .insert_half, .element = long, .bytes = 32 },
        .{ .name = "vinsertf128_pd256", .form = .insert_half, .element = long, .bytes = 32 },
        .{ .name = "phaddw128", .form = .horizontal, .element = short, .bytes = 16 },
        .{ .name = "phaddw256", .form = .horizontal, .element = short, .bytes = 32 },
        .{ .name = "phaddd128", .form = .horizontal, .element = int, .bytes = 16 },
        .{ .name = "phaddd256", .form = .horizontal, .element = int, .bytes = 32 },
        .{ .name = "phaddsw128", .form = .horizontal, .element = short, .bytes = 16, .op = .add_saturated },
        .{ .name = "phaddsw256", .form = .horizontal, .element = short, .bytes = 32, .op = .add_saturated },
        .{ .name = "phsubw128", .form = .horizontal, .element = short, .bytes = 16, .op = .sub },
        .{ .name = "phsubw256", .form = .horizontal, .element = short, .bytes = 32, .op = .sub },
        .{ .name = "phsubd128", .form = .horizontal, .element = int, .bytes = 16, .op = .sub },
        .{ .name = "phsubd256", .form = .horizontal, .element = int, .bytes = 32, .op = .sub },
        .{ .name = "phsubsw128", .form = .horizontal, .element = short, .bytes = 16, .op = .sub_saturated },
        .{ .name = "phsubsw256", .form = .horizontal, .element = short, .bytes = 32, .op = .sub_saturated },
        .{ .name = "haddps", .form = .horizontal, .element = single, .bytes = 16, .op = .float_add },
        .{ .name = "haddps256", .form = .horizontal, .element = single, .bytes = 32, .op = .float_add },
        .{ .name = "haddpd", .form = .horizontal, .element = double, .bytes = 16, .op = .float_add },
        .{ .name = "haddpd256", .form = .horizontal, .element = double, .bytes = 32, .op = .float_add },
        .{ .name = "hsubps", .form = .horizontal, .element = single, .bytes = 16, .op = .float_sub },
        .{ .name = "hsubps256", .form = .horizontal, .element = single, .bytes = 32, .op = .float_sub },
        .{ .name = "hsubpd", .form = .horizontal, .element = double, .bytes = 16, .op = .float_sub },
        .{ .name = "hsubpd256", .form = .horizontal, .element = double, .bytes = 32, .op = .float_sub },
    };
}

fn emit(ctx: *Context, node: u32, a: *c.ig_value, b: *c.ig_value, result: types.Id, picks: Picks) Error!Value {
    const builder = ctx.function.?.builder;
    const count = ctx.types.get(result).count.?;
    var mask: [32]u32 = undefined;
    var zeros = false;
    for (picks.lanes[0..picks.len], mask[0..picks.len]) |pick, *out| {
        zeros = zeros or pick == zeroed;
        out.* = if (pick == zeroed) 0 else @intCast(pick);
    }
    const ty = try ctx.irType(node, result);
    var made = try ctx.check(node, c.ig_shuffle(builder, a, b, ty, &mask, count));
    if (!zeros) return .{ .type = result, .value = made };

    // NOTE: a lane that is to be zero is taken again from a vector of zeros.
    const none = try vector.zero(ctx, node, result);
    var again: [32]u32 = undefined;
    for (picks.lanes[0..picks.len], again[0..picks.len], 0..) |pick, *out, index| {
        out.* = @intCast(if (pick == zeroed) picks.len + index else index);
    }
    made = try ctx.check(node, c.ig_shuffle(builder, made, none, ty, &again, count));
    return .{ .type = result, .value = made };
}

// NOTE: the picks of the forms that choose lanes by an immediate, `per` being the lanes of a 128-bit half.
fn choose(form: Form, imm: u32, per: usize, total: usize) Picks {
    var picks = Picks{ .len = total };
    for (picks.lanes[0..total], 0..) |*out, index| {
        const base = index / per * per;
        const within = index - base;
        const other = total + base;
        out.* = @intCast(switch (form) {
            .dwords, .permute_floats => base + (imm >> @intCast(within * 2) & 3),
            .low_words => if (within < 4) base + (imm >> @intCast(within * 2) & 3) else index,
            .high_words => if (within < 4) index else base + 4 + (imm >> @intCast((within - 4) * 2) & 3),
            .two_floats => blk: {
                const chosen = imm >> @intCast(within * 2) & 3;
                break :blk if (within < 2) base + chosen else other + chosen;
            },
            .two_doubles => (if (within == 0) base else other) + (imm >> @intCast(index) & 1),
            // NOTE: `pblendw` uses its eight bits again in the second half.
            .blend => index + (if (imm >> @intCast(index % 8) & 1 != 0) total else 0),
            .permute_doubles => base + (imm >> @intCast(index) & 1),
            .quads => imm >> @intCast(index * 2) & 3,
            else => unreachable,
        });
    }
    return picks;
}

// NOTE: each half of the result is a half of the concatenated vectors shifted right by `imm` bytes.
fn alignBytes(imm: u32, total: usize) Picks {
    var picks = Picks{ .len = total };
    for (picks.lanes[0..total], 0..) |*out, index| {
        const base = index / 16 * 16;
        const from = index - base + imm;
        out.* = if (from < 16)
            @intCast(total + base + from)
        else if (from < 32)
            @intCast(base + from - 16)
        else
            zeroed;
    }
    return picks;
}

fn moveBytes(imm: u32, total: usize, left: bool) Picks {
    var picks = Picks{ .len = total };
    for (picks.lanes[0..total], 0..) |*out, index| {
        const base = index / 16 * 16;
        const within: i64 = @intCast(index - base);
        const from = if (left) within - imm else within + imm;
        out.* = if (from >= 0 and from < 16) @intCast(@as(i64, @intCast(base)) + from) else zeroed;
    }
    return picks;
}

// NOTE: of four 64-bit lanes from each vector, and each selector also has a bit that zeroes.
fn selectHalves(imm: u32) Picks {
    var picks = Picks{ .len = 4 };
    for (0..2) |half| {
        const selector = imm >> @intCast(half * 4);
        for (0..2) |lane| {
            const chosen = (selector & 3) * 2 + lane;
            picks.lanes[half * 2 + lane] = if (selector & 8 != 0) zeroed else @intCast(chosen);
        }
    }
    return picks;
}

fn horizontal(ctx: *Context, node: u32, entry: Shuffle, a: *c.ig_value, b: *c.ig_value) Error!Value {
    const kind = try x86_builtin.shape(ctx, node, entry.element, entry.bytes);
    const total: usize = @intCast(ctx.types.get(kind).count.?);
    const per = total / (entry.bytes / 16);

    var evens = Picks{ .len = total };
    var odds = Picks{ .len = total };
    for (0..total) |index| {
        const base = index / per * per;
        const within = index - base;
        const source = if (within < per / 2) base else total + base;
        const lane = source + within % (per / 2) * 2;
        evens.lanes[index] = @intCast(lane);
        odds.lanes[index] = @intCast(lane + 1);
    }
    const first = (try emit(ctx, node, a, b, kind, evens)).value;
    const second = (try emit(ctx, node, a, b, kind, odds)).value;

    const builder = ctx.function.?.builder;
    const ty = try ctx.irType(node, kind);
    const made = switch (entry.op) {
        .add => c.ig_add(builder, first, second, 0),
        .sub => c.ig_sub(builder, first, second, 0),
        .float_add => c.ig_fadd(builder, first, second, 0),
        .float_sub => c.ig_fsub(builder, first, second, 0),
        .add_saturated => c.ig_vector_op(builder, c.IG_VECTOR_ADD_SAT_S, 0, first, second, ty),
        .sub_saturated => c.ig_vector_op(builder, c.IG_VECTOR_SUB_SAT_S, 0, first, second, ty),
    };
    return .{ .type = kind, .value = try ctx.check(node, made) };
}

fn arity(form: Form) usize {
    return switch (form) {
        .horizontal => 2,
        .two_floats, .two_doubles, .blend, .align_bytes, .halves, .insert_half => 3,
        else => 2,
    };
}

pub fn call(ctx: *Context, node: u32, name: []const u8, arguments: []const u32) Error!?Value {
    const entry = for (shuffles()) |entry| {
        if (std.mem.eql(u8, name, entry.name)) break entry;
    } else return null;
    if (arguments.len != arity(entry.form)) return ctx.fail(node, "wrong number of arguments");

    const operand = x86_builtin.operand;
    const a = try operand(ctx, node, arguments[0], entry.element, entry.bytes);
    const kind = try x86_builtin.shape(ctx, node, entry.element, entry.bytes);
    const half = try x86_builtin.shape(ctx, node, entry.element, 16);
    const total: usize = @intCast(ctx.types.get(kind).count.?);
    const per = total / (entry.bytes / 16);

    switch (entry.form) {
        .horizontal => {
            const b = try operand(ctx, node, arguments[1], entry.element, entry.bytes);
            return try horizontal(ctx, node, entry, a, b);
        },
        .dwords, .low_words, .high_words, .permute_floats, .permute_doubles, .quads => {
            const imm = try x86_builtin.immediate(ctx, node, arguments[1]);
            return try emit(ctx, node, a, a, kind, choose(entry.form, imm, per, total));
        },
        .two_floats, .two_doubles, .blend => {
            const b = try operand(ctx, node, arguments[1], entry.element, entry.bytes);
            const imm = try x86_builtin.immediate(ctx, node, arguments[2]);
            return try emit(ctx, node, a, b, kind, choose(entry.form, imm, per, total));
        },
        .unpack_low, .unpack_high => {
            const b = try operand(ctx, node, arguments[1], entry.element, entry.bytes);
            const first: usize = if (entry.form == .unpack_low) 0 else total / 2;
            var picks = Picks{ .len = total };
            for (picks.lanes[0..total], 0..) |*out, index| {
                out.* = @intCast(first + index / 2 + index % 2 * total);
            }
            return try emit(ctx, node, a, b, kind, picks);
        },
        .halves => {
            const b = try operand(ctx, node, arguments[1], entry.element, entry.bytes);
            const imm = try x86_builtin.immediate(ctx, node, arguments[2]);
            return try emit(ctx, node, a, b, kind, selectHalves(imm));
        },
        .align_bytes => {
            const b = try operand(ctx, node, arguments[1], entry.element, entry.bytes);
            const bytes = try x86_builtin.byteCount(ctx, node, arguments[2]);
            return try emit(ctx, node, a, b, kind, alignBytes(bytes, total));
        },
        .bytes_left, .bytes_right => {
            const bytes = try x86_builtin.byteCount(ctx, node, arguments[1]);
            return try emit(ctx, node, a, a, kind, moveBytes(bytes, total, entry.form == .bytes_left));
        },
        .extract_half => {
            const first: i16 = @intCast((try x86_builtin.immediate(ctx, node, arguments[1]) & 1) * 2);
            var picks = Picks{ .len = 2 };
            picks.lanes[0] = first;
            picks.lanes[1] = first + 1;
            return try emit(ctx, node, a, a, half, picks);
        },
        .insert_half => {
            const given = try operand(ctx, node, arguments[1], entry.element, 16);
            const imm = try x86_builtin.immediate(ctx, node, arguments[2]) & 1;
            var doubled = Picks{ .len = 4 };
            doubled.lanes[0..4].* = .{ 0, 1, 0, 1 };
            const wide = (try emit(ctx, node, given, given, kind, doubled)).value.?;
            var picks = Picks{ .len = 4 };
            picks.lanes[0..4].* = if (imm == 0) .{ 4, 5, 2, 3 } else .{ 0, 1, 6, 7 };
            return try emit(ctx, node, a, wide, kind, picks);
        },
    }
}
