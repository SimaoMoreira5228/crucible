const std = @import("std");

pub const Arguments = struct {
    inputs: std.ArrayList([]const u8) = .empty,
    // NOTE: objects, archives and libraries, handed to the linker in order.
    linker: std.ArrayList([]const u8) = .empty,
    include_directories: std.ArrayList([]const u8) = .empty,
    // NOTE: `-D` and `-U` as source lines read before each file.
    definitions: std.ArrayList(u8) = .empty,
    output: ?[]const u8 = null,
    compile_only: bool = false,
    emit_ir: bool = false,
    optimization: u8 = 0,

    pub fn parse(arena: std.mem.Allocator, args: []const []const u8) !Arguments {
        var result = Arguments{};
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            const argument = args[index];
            if (argument.len < 2 or argument[0] != '-') {
                const list = if (std.mem.endsWith(u8, argument, ".c")) &result.inputs else &result.linker;
                try list.append(arena, argument);
                continue;
            }

            if (std.mem.eql(u8, argument, "--emit-ir")) {
                result.emit_ir = true;
                result.compile_only = true;
                continue;
            }
            const option = argument[1];
            var value = argument[2..];
            if (std.mem.findScalar(u8, "oIDUlL", option) != null and value.len == 0) {
                index += 1;
                if (index == args.len) return error.MissingValue;
                value = args[index];
            }
            switch (option) {
                'c' => result.compile_only = true,
                'o' => result.output = value,
                'I' => try result.include_directories.append(arena, value),
                'D' => {
                    const equals = std.mem.findScalar(u8, value, '=');
                    const name = value[0 .. equals orelse value.len];
                    const body = if (equals) |at| value[at + 1 ..] else "1";
                    try result.definitions.print(arena, "#define {s} {s}\n", .{ name, body });
                },
                'U' => try result.definitions.print(arena, "#undef {s}\n", .{value}),
                'l', 'L' => try result.linker.append(arena, try std.mem.concat(arena, u8, &.{ argument[0..2], value })),
                'O' => result.optimization = if (value.len == 0) 1 else switch (value[0]) {
                    '0'...'3' => value[0] - '0',
                    else => 2,
                },
                // TODO: `-g`, `-M*` and `-E`. Warning and dialect options are accepted and ignored.
                else => if (std.mem.startsWith(u8, argument, "-pthread")) try result.linker.append(arena, argument),
            }
        }
        return result;
    }
};
