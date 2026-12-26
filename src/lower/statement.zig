const std = @import("std");
const c = @import("ingot");
const context = @import("context.zig");
const types = @import("../sema/types.zig");
const constant = @import("constant.zig");
const expression = @import("expression.zig");
const control = @import("control.zig");
const scope_exit = @import("scope_exit.zig");
const local = @import("local.zig");

const Context = context.Context;
const Error = context.Error;

const goto_into_scope = "goto enters the scope of a variable length array or cleanup variable";

pub fn statement(ctx: *Context, node: u32) Error!void {
    try ctx.checkCancelled();
    const function = ctx.function.?;
    switch (ctx.tag(node)) {
        .label, .case, .default, .case_range => {},
        // NOTE: code after a jump goes into a block of its own, which nothing reaches unless it holds a label.
        else => if (function.terminated) control.at(ctx, try control.newBlock(ctx, node)),
    }
    ctx.locate(node);

    switch (ctx.tag(node)) {
        .compound => {
            const scope = ctx.enterScope();
            const outer = function.scope;
            function.scope = scope;
            defer function.scope = outer;
            const depth = function.exits.items.len;
            for (try ctx.children(node)) |child| {
                try statement(ctx, child);
            }
            try scope_exit.release(ctx, node, depth);
            function.exits.shrinkRetainingCapacity(depth);
            try ctx.leaveScope(scope);
        },
        .declaration => try local.declaration(ctx, node),
        .static_assert => try constant.staticAssert(ctx, node),
        .empty_statement => {},
        .assembly => try assembly(ctx, node),
        .expression_statement => _ = try expression.rvalue(ctx, (try ctx.children(node))[0]),
        .@"return" => try returnStatement(ctx, node),
        .@"if" => try ifStatement(ctx, node),
        .@"while", .do_while, .@"for" => try loop(ctx, node),
        .@"break" => {
            const found = function.loop orelse return ctx.fail(node, "break outside a loop");
            try scope_exit.release(ctx, node, found.exit_depth);
            try control.jump(ctx, node, found.exit);
        },
        .@"continue" => {
            const found = function.loop orelse return ctx.fail(node, "continue outside a loop");
            const target = found.next orelse return ctx.fail(node, "continue outside a loop");
            try scope_exit.release(ctx, node, found.next_depth);
            try control.jump(ctx, node, target);
        },
        .@"switch" => try switchStatement(ctx, node),
        .case, .case_range, .default => try caseLabel(ctx, node),
        .label => {
            const id = ctx.token(node).id;
            const target = try labelBlock(ctx, node, id);
            const exits = try ctx.arena.dupe(scope_exit.Exit, function.exits.items);
            if ((try function.defined_labels.fetchPut(ctx.arena, id, .{ .exits = exits })) != null) {
                return ctx.fail(node, "duplicate label");
            }
            const previous = function.current.?;
            const was_terminated = function.terminated;
            if (function.pending_gotos.fetchRemove(id)) |pending| {
                for (pending.value.items) |jump| {
                    if (!scope_exit.isPrefix(exits, jump.exits)) {
                        return ctx.fail(node, goto_into_scope);
                    }
                    control.at(ctx, jump.block);
                    try scope_exit.releaseFrom(ctx, node, jump.exits, exits.len);
                    try control.jump(ctx, node, target);
                }
            }
            control.at(ctx, previous);
            function.terminated = was_terminated;
            try control.jump(ctx, node, target);
            control.at(ctx, target);
            for (try ctx.children(node)) |child| {
                try statement(ctx, child);
            }
        },
        .computed_goto => try computedGoto(ctx, node),
        .goto => {
            const id = ctx.token((try ctx.children(node))[0]).id;
            const exits = function.exits.items;
            if (function.defined_labels.get(id)) |label| {
                if (!scope_exit.isPrefix(label.exits, exits)) {
                    return ctx.fail(node, goto_into_scope);
                }
                try scope_exit.release(ctx, node, label.exits.len);
                try control.jump(ctx, node, try labelBlock(ctx, node, id));
            } else {
                const block = try control.newBlock(ctx, node);
                const entry = try function.pending_gotos.getOrPut(ctx.arena, id);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(ctx.arena, .{
                    .block = block,
                    .exits = try ctx.arena.dupe(scope_exit.Exit, exits),
                });
                try control.jump(ctx, node, block);
            }
        },
        else => return ctx.fail(node, "this statement is not supported yet"),
    }
}

// NOTE: the value of a GNU `({ ... })`, which is that of its last statement when that is an expression.
pub fn blockValue(ctx: *Context, node: u32) Error!context.Value {
    const scope = ctx.enterScope();
    const function = ctx.function.?;
    const outer = function.scope;
    function.scope = scope;
    defer function.scope = outer;

    var result = context.Value{ .type = types.void_type };
    const depth = function.exits.items.len;
    const children = try ctx.children(node);
    for (children, 0..) |child, index| {
        if (index + 1 == children.len and ctx.tag(child) == .expression_statement) {
            if (function.terminated) control.at(ctx, try control.newBlock(ctx, child));
            result = try expression.rvalue(ctx, (try ctx.children(child))[0]);
        } else {
            try statement(ctx, child);
        }
    }
    if (scope_exit.hasCleanups(function.exits.items, depth)) {
        result = try scope_exit.preserve(ctx, node, result);
    }
    try scope_exit.release(ctx, node, depth);
    function.exits.shrinkRetainingCapacity(depth);
    try ctx.leaveScope(scope);
    return result;
}

// TODO: inline assembly. Only a template that emits no instruction is accepted, which leaves every operand as
// it was, apart from the outputs tied to an input, and orders memory accesses if it says it touches memory.
fn assembly(ctx: *Context, node: u32) Error!void {
    var index = ctx.tree.nodes.items(.token)[node] + 1;
    while (index < ctx.tokens.len and !ctx.tokens[index].is(.l_paren)) index += 1;
    index += 1;
    while (index < ctx.tokens.len and ctx.tokens[index].kind == .string) : (index += 1) {
        const text = ctx.tokens[index].text;
        const body = text[1 .. text.len - 1];
        if (body.len != 0 and !std.mem.eql(u8, body, "nop") and !std.mem.startsWith(u8, body, ".p2align")) {
            return ctx.fail(node, "inline assembly is not supported yet");
        }
    }
    var clobbers_memory = false;
    while (index < ctx.tokens.len and !ctx.tokens[index].is(.semicolon)) : (index += 1) {
        const token = ctx.tokens[index];
        if (token.kind == .string and std.mem.eql(u8, token.text, "\"memory\"")) clobbers_memory = true;
    }

    var outputs: std.ArrayList(u32) = .empty;
    for (try ctx.children(node)) |operand| {
        if (ctx.tag(operand) == .asm_output) {
            try outputs.append(ctx.arena, operand);
            continue;
        }
        const value = (try ctx.children(operand))[0];
        const constraint = ctx.token(operand).text;
        const tied = std.fmt.parseInt(usize, constraint[1 .. constraint.len - 1], 10) catch {
            _ = try expression.rvalue(ctx, value);
            continue;
        };
        if (tied >= outputs.items.len) return ctx.fail(operand, "no such operand");
        const source = try expression.rvalue(ctx, value);
        const target = try expression.lvalue(ctx, (try ctx.children(outputs.items[tied]))[0]);
        _ = try expression.write(ctx, operand, target, source);
    }
    if (clobbers_memory) _ = try ctx.check(node, c.ig_fence(ctx.function.?.builder, c.IG_ORDERING_SEQ_CST));
}

fn labelBlock(ctx: *Context, node: u32, id: @import("../lex/identifiers.zig").Id) Error!*c.ig_block {
    const entry = try ctx.function.?.labels.getOrPut(ctx.arena, id);
    if (!entry.found_existing) entry.value_ptr.* = try control.newBlock(ctx, node);
    return entry.value_ptr.*;
}

fn computedGoto(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    if (function.exits.items.len != 0) {
        return ctx.fail(node, "computed goto with an active variable length array or cleanup is unsupported");
    }
    const target = try expression.rvalue(ctx, (try ctx.children(node))[0]);
    const selector = try expression.convert(ctx, node, target, types.unsigned_long);
    if (function.dispatch == null) {
        const long = try ctx.irType(node, types.unsigned_long);
        function.dispatch = .{
            .block = try control.newBlock(ctx, node),
            .target = try ctx.check(node, c.ig_builder_var(function.builder, long)),
        };
    }
    try ctx.succeed(node, c.ig_builder_def(function.builder, function.dispatch.?.target, selector.value));
    try control.jump(ctx, node, function.dispatch.?.block);
}

// NOTE: the switch over every label whose address is taken, built once all the jumps to it exist.
pub fn finishDispatch(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    const dispatch = function.dispatch orelse return;
    const labels = function.addressed_labels.items;
    const values = try ctx.arena.alloc(u64, labels.len);
    const blocks = try ctx.arena.alloc(*c.ig_block, labels.len);
    for (labels, values, blocks, 1..) |id, *number, *block, position| {
        if (function.defined_labels.get(id)) |label| {
            if (label.exits.len != 0) {
                return ctx.fail(node, "computed goto into a variable length array or cleanup scope is unsupported");
            }
        }
        number.* = position;
        block.* = try labelBlock(ctx, node, id);
    }
    const nowhere = try control.newBlock(ctx, node);
    control.at(ctx, dispatch.block);
    try ctx.succeed(node, c.ig_builder_switch(
        function.builder,
        try ctx.check(node, c.ig_builder_use(function.builder, dispatch.target)),
        nowhere,
        values.ptr,
        @ptrCast(blocks.ptr),
        labels.len,
    ));
    control.at(ctx, nowhere);
    try ctx.succeed(node, c.ig_builder_unreachable(function.builder));
    function.terminated = true;
}

fn returnStatement(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    const parts = try ctx.children(node);
    const note = try ctx.note(node);
    var value: ?*c.ig_value = null;
    if (note.tail) {
        if (scope_exit.hasCleanups(function.exits.items, 0)) {
            return ctx.fail(node, "musttail cannot skip a cleanup function");
        }
        if (parts.len != 1 or ctx.tag(parts[0]) != .call) {
            return ctx.fail(node, "musttail applies only to returning a function call");
        }
        ctx.tail_call = true;
        defer ctx.tail_call = false;
        const found = try expression.rvalue(ctx, parts[0]);
        if (function.result != types.void_type and found.value == null) {
            return ctx.fail(node, "return without a value");
        }
        value = found.value;
    } else if (parts.len > 0) {
        const found = try expression.rvalue(ctx, parts[0]);
        if (function.result != types.void_type) {
            var converted = try expression.convert(ctx, node, found, function.result);
            if (scope_exit.hasCleanups(function.exits.items, 0)) {
                converted = try scope_exit.preserve(ctx, node, converted);
            }
            value = converted.value;
        }
    } else if (function.result != types.void_type) {
        return ctx.fail(node, "return without a value");
    }
    try scope_exit.returnCleanups(ctx, node);
    try ctx.succeed(node, c.ig_builder_ret(function.builder, value));
    function.terminated = true;
}

fn ifStatement(ctx: *Context, node: u32) Error!void {
    const parts = try ctx.children(node);
    const then = try control.newBlock(ctx, node);
    const done = try control.newBlock(ctx, node);
    const otherwise = if (parts.len > 2) try control.newBlock(ctx, node) else done;
    try control.branch(ctx, node, try expression.condition(ctx, parts[0]), then, otherwise);

    control.at(ctx, then);
    try statement(ctx, parts[1]);
    try control.jump(ctx, node, done);
    if (parts.len > 2) {
        control.at(ctx, otherwise);
        try statement(ctx, parts[2]);
        try control.jump(ctx, node, done);
    }
    control.at(ctx, done);
}

fn loop(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    const parts = try ctx.children(node);
    const kind = ctx.tag(node);
    const scope = ctx.enterScope();
    const outer_depth = function.exits.items.len;

    var test_node: ?u32 = null;
    var step: ?u32 = null;
    var body = parts[1];
    switch (kind) {
        .@"while" => test_node = parts[0],
        .do_while => {
            body = parts[0];
            test_node = parts[1];
        },
        else => {
            if (ctx.tag(parts[0]) == .declaration) {
                try local.declaration(ctx, parts[0]);
            } else if (ctx.tag(parts[0]) != .for_omitted) {
                _ = try expression.rvalue(ctx, parts[0]);
            }
            if (ctx.tag(parts[1]) != .for_omitted) test_node = parts[1];
            if (ctx.tag(parts[2]) != .for_omitted) step = parts[2];
            body = parts[3];
        },
    }

    const header = try control.newBlock(ctx, node);
    const inside = try control.newBlock(ctx, node);
    const next = try control.newBlock(ctx, node);
    const exit = try control.newBlock(ctx, node);
    try control.jump(ctx, node, if (kind == .do_while) inside else header);

    control.at(ctx, header);
    if (test_node) |found| {
        ctx.locate(found);
        try control.branch(ctx, node, try expression.condition(ctx, found), inside, exit);
    } else {
        try control.jump(ctx, node, inside);
    }

    const outer = function.loop;
    const depth = function.exits.items.len;
    function.loop = .{ .exit = exit, .next = next, .exit_depth = depth, .next_depth = depth };
    control.at(ctx, inside);
    try statement(ctx, body);
    try control.jump(ctx, node, next);
    function.loop = outer;

    control.at(ctx, next);
    if (step) |found| {
        ctx.locate(found);
        _ = try expression.rvalue(ctx, found);
    }
    try control.jump(ctx, node, header);

    control.at(ctx, exit);
    try scope_exit.release(ctx, node, outer_depth);
    function.exits.shrinkRetainingCapacity(outer_depth);
    try ctx.leaveScope(scope);
}

fn switchStatement(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    const parts = try ctx.children(node);
    var selector = try expression.rvalue(ctx, parts[0]);
    if (!ctx.types.isInteger(selector.type)) return ctx.fail(node, "switch needs an integer");
    selector = try expression.convert(ctx, node, selector, ctx.types.promote(selector.type));

    // NOTE: the cases are only known after the body, so the dispatch is emitted last.
    const dispatch = try control.newBlock(ctx, node);
    const exit = try control.newBlock(ctx, node);
    try control.jump(ctx, node, dispatch);

    var cases = context.Switch{ .selector = selector.type, .depth = function.exits.items.len };
    const outer_switch = function.switching;
    const outer_loop = function.loop;
    function.switching = &cases;
    function.loop = .{
        .exit = exit,
        .next = if (outer_loop) |found| found.next else null,
        .exit_depth = function.exits.items.len,
        .next_depth = if (outer_loop) |found| found.next_depth else 0,
    };
    const body_start = try control.newBlock(ctx, node);
    cases.body_start = body_start;
    control.at(ctx, body_start);
    try statement(ctx, parts[1]);
    try control.jump(ctx, node, exit);
    function.switching = outer_switch;
    function.loop = outer_loop;

    control.at(ctx, dispatch);
    // NOTE: ranges are compared for one after the other, ahead of the table of single values.
    for (cases.ranges.items) |range| {
        const b = function.builder;
        const low = try expression.integer(ctx, node, selector.type, range.low);
        const span = try expression.integer(ctx, node, selector.type, @bitCast(range.span));
        const above = try ctx.check(node, c.ig_sub(b, selector.value, low.value, 0));
        const inside = try ctx.check(node, c.ig_icmp(b, c.IG_CMP_ULE, above, span.value));
        const next = try control.newBlock(ctx, node);
        try control.branch(ctx, node, inside, range.block, next);
        control.at(ctx, next);
        function.terminated = false;
    }
    try ctx.succeed(node, c.ig_builder_switch(
        function.builder,
        selector.value,
        cases.fallback orelse exit,
        cases.values.items.ptr,
        @ptrCast(cases.blocks.items.ptr),
        cases.values.items.len,
    ));
    function.terminated = true;
    control.at(ctx, exit);
}

fn caseLabel(ctx: *Context, node: u32) Error!void {
    const function = ctx.function.?;
    const cases = function.switching orelse return ctx.fail(node, "case outside a switch");
    const parts = try ctx.children(node);
    if (function.exits.items.len != cases.depth) {
        return ctx.fail(node, "switch jumps into the scope of a variable length array or cleanup variable");
    }
    const block = try control.newBlock(ctx, node);
    if (function.current.? == cases.body_start.?) {
        try ctx.succeed(node, c.ig_builder_unreachable(function.builder));
        function.terminated = true;
    } else {
        try control.jump(ctx, node, block);
    }

    var body = parts;
    if (ctx.tag(node) == .case_range) {
        const low = constant.fit(ctx, cases.selector, (try constant.evaluate(ctx, parts[0])).value);
        const high = constant.fit(ctx, cases.selector, (try constant.evaluate(ctx, parts[1])).value);
        const signed = ctx.types.get(cases.selector).signed;
        const empty = if (signed) high < low else @as(u64, @bitCast(high)) < @as(u64, @bitCast(low));
        // NOTE: a range that runs backwards matches nothing.
        if (!empty) try cases.ranges.append(ctx.arena, .{ .low = low, .span = @bitCast(high -% low), .block = block });
        body = parts[2..];
    } else if (ctx.tag(node) == .case) {
        const found = try constant.evaluate(ctx, parts[0]);
        const bits = ctx.types.get(cases.selector).bits;
        const mask: u64 = if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
        const value = @as(u64, @bitCast(constant.fit(ctx, cases.selector, found.value))) & mask;
        if (std.mem.findScalar(u64, cases.values.items, value) != null) return ctx.fail(node, "duplicate case");
        try cases.values.append(ctx.arena, value);
        try cases.blocks.append(ctx.arena, block);
        body = parts[1..];
    } else {
        if (cases.fallback != null) return ctx.fail(node, "duplicate default");
        cases.fallback = block;
    }

    control.at(ctx, block);
    for (body) |child| {
        try statement(ctx, child);
    }
}
