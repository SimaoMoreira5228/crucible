const std = @import("std");
const crucible = @import("crucible");

// TODO: gcc compatible options, system headers and linking, as `ingot cc`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var input: ?[]const u8 = null;
    var output: []const u8 = "a.o";
    var optimization: u8 = 0;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (std.mem.eql(u8, argument, "-o") and index + 1 < args.len) {
            index += 1;
            output = args[index];
        } else if (argument.len == 3 and std.mem.startsWith(u8, argument, "-O") and std.ascii.isDigit(argument[2])) {
            optimization = argument[2] - '0';
        } else if (!std.mem.eql(u8, argument, "-c")) {
            input = argument;
        }
    }

    const path = input orelse {
        std.debug.print("usage: crucible [-O0..3] [-c] file.c [-o file.o]\n", .{});
        std.process.exit(1);
    };
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
    switch (try crucible.compile(init.gpa, arena, init.io, path, source, .{}, optimization)) {
        .object => |bytes| try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output, .data = bytes }),
        .failed => |diagnostic| {
            std.debug.print("{s}:{d}: error: {s}\n", .{ path, diagnostic.line, diagnostic.message });
            std.process.exit(1);
        },
    }
}
