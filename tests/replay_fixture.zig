const std = @import("std");
const crucible = @import("crucible");

const gpa = std.testing.allocator;
const io = std.testing.io;

// NOTE: a directory of sources seen without any cache, through caches that live as long as the fixture,
// and through caches read back from disk. Each observation has to agree with the one without a cache.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    main: []const u8 = "",
    directories: [2][]const u8 = undefined,
    lexical: crucible.LexicalCache,
    capsules: crucible.CapsuleCache,
    semantic: crucible.SemanticCache,
    queries: crucible.QueryCache,

    pub fn init(self: *Fixture) !void {
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(gpa),
            .lexical = .init(gpa, io),
            .capsules = .init(gpa, io),
            .semantic = .init(gpa, io),
            .queries = .init(gpa, io, .{}),
        };
        const arena = self.arena.allocator();
        self.root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &self.tmp.sub_path });
        self.main = try self.join("main.c");
        self.directories = .{ try self.join("first"), try self.join("second") };
        for ([_][]const u8{ "first", "second", "quote" }) |name| {
            try self.tmp.dir.createDirPath(io, name);
        }
    }

    pub fn deinit(self: *Fixture) void {
        self.queries.deinit();
        self.semantic.deinit();
        self.capsules.deinit();
        self.lexical.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn join(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    pub fn write(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    pub fn remove(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.deleteFile(io, name);
    }

    fn options(self: *Fixture) !crucible.Options {
        const quote = try self.arena.allocator().alloc([]const u8, 1);
        quote[0] = try self.join("quote");
        return .{ .quote_directories = quote, .directories = &self.directories };
    }

    // NOTE: the tokens with their locations, the diagnostics and the dependencies, as text.
    pub fn observe(self: *Fixture, source: []const u8) ![]const u8 {
        try self.write("main.c", source);
        const clean = try self.preprocess(source, try self.options());

        var session = try self.options();
        session.cache = &self.lexical;
        session.preprocessor_cache = &self.capsules;
        for (0..2) |_| {
            try std.testing.expectEqualStrings(clean, try self.preprocess(source, session));
        }

        const capsule_directory = try self.join("capsules");
        for (0..2) |_| {
            var capsules = try crucible.CapsuleCache.initPersistent(gpa, io, capsule_directory);
            defer capsules.deinit();
            var persistent = try self.options();
            persistent.preprocessor_cache = &capsules;
            try std.testing.expectEqualStrings(clean, try self.preprocess(source, persistent));
        }

        try self.observeQueries(source);
        try self.observeCompiles(source);
        return clean;
    }

    fn preprocess(self: *Fixture, source: []const u8, preprocessor_options: crucible.Options) ![]const u8 {
        const arena = self.arena.allocator();
        var pp = try crucible.Preprocessor.init(gpa, arena, io, preprocessor_options);
        defer pp.deinit();
        try pp.start(self.main, source);

        var tokens: std.ArrayList(crucible.Token) = .empty;
        var failed = false;
        while (true) {
            const token = pp.next() catch |err| switch (err) {
                error.PreprocessFailed => {
                    failed = true;
                    break;
                },
                else => return err,
            };
            if (token.kind == .end) break;
            try tokens.append(arena, token);
        }

        var text: std.ArrayList(u8) = .empty;
        // NOTE: a recording holds its tokens back, so how many precede an error differs, and none are used.
        if (failed) tokens.clearRetainingCapacity();
        for (tokens.items) |token| {
            try text.print(arena, "{s} @{s}:{d}\n", .{ token.text, pp.file_names.items[token.file], token.line });
        }
        for (if (failed) &.{} else pp.pragmas.items) |pragma| {
            try text.print(arena, "pragma at {d}:", .{pragma.position});
            for (pragma.tokens) |token| try text.print(arena, " {s}", .{token.text});
            try text.print(arena, " @{s}:{d}\n", .{ pp.file_names.items[pragma.tokens[0].file], pragma.tokens[0].line });
        }
        for (pp.warnings.items) |warning| {
            try text.print(arena, "warning {s}:{d}: {s}\n", .{ warning.path, warning.line, warning.message });
        }
        if (failed) {
            const diagnostic = pp.diagnostic;
            try text.print(arena, "error {s}:{d}: {s}\n", .{ diagnostic.path, diagnostic.line, diagnostic.message });
            return text.items;
        }

        var dependencies: std.ArrayList([]const u8) = .empty;
        var loaded = pp.loaded.keyIterator();
        while (loaded.next()) |path| try dependencies.append(arena, path.*);
        try dependencies.appendSlice(arena, pp.embedded.items);
        std.mem.sort([]const u8, dependencies.items, {}, lessThan);
        for (dependencies.items) |path| try text.print(arena, "depends {s}\n", .{path});
        return text.items;
    }

    fn observeQueries(self: *Fixture, source: []const u8) !void {
        const preprocessor_options = try self.options();
        const clean = try self.query(null, source, preprocessor_options);
        try std.testing.expectEqualStrings(clean, try self.query(&self.queries, source, preprocessor_options));

        const directory = try self.join("queries");
        for (0..2) |_| {
            var persistent = try crucible.QueryCache.initPersistent(gpa, io, .{}, directory, .{});
            defer persistent.deinit();
            try std.testing.expectEqualStrings(clean, try self.query(&persistent, source, preprocessor_options));
        }
    }

    fn query(
        self: *Fixture,
        cache: ?*crucible.QueryCache,
        source: []const u8,
        preprocessor_options: crucible.Options,
    ) ![]const u8 {
        const arena = self.arena.allocator();
        var warnings: std.ArrayList(crucible.Warning) = .empty;
        var includes: std.ArrayList([]const u8) = .empty;
        const settings = crucible.Settings{ .warnings = &warnings, .includes = &includes };
        const result = if (cache) |found|
            try found.query(arena, self.main, source, preprocessor_options, settings, .tokens)
        else
            try crucible.query(gpa, arena, io, self.main, source, preprocessor_options, settings, .tokens);

        var text: std.ArrayList(u8) = .empty;
        switch (result) {
            .data => |bytes| try text.appendSlice(arena, bytes),
            .failed => |diagnostic| {
                try text.print(arena, "error {s}:{d}: {s}", .{ diagnostic.path, diagnostic.line, diagnostic.message });
            },
        }
        for (warnings.items) |warning| {
            try text.print(arena, "\nwarning {s}:{d}: {s}", .{ warning.path, warning.line, warning.message });
        }
        std.mem.sort([]const u8, includes.items, {}, lessThan);
        for (includes.items) |path| try text.print(arena, "\ndepends {s}", .{path});
        return text.items;
    }

    fn observeCompiles(self: *Fixture, source: []const u8) !void {
        const clean = try self.compile(source, try self.options(), null);

        var session = try self.options();
        session.cache = &self.lexical;
        session.preprocessor_cache = &self.capsules;
        for (0..2) |_| {
            try std.testing.expectEqualStrings(clean, try self.compile(source, session, &self.semantic));
        }

        const capsule_directory = try self.join("capsules");
        const semantic_directory = try self.join("semantic");
        for (0..2) |_| {
            var capsules = try crucible.CapsuleCache.initPersistent(gpa, io, capsule_directory);
            defer capsules.deinit();
            var semantic = try crucible.SemanticCache.initPersistent(gpa, io, semantic_directory);
            defer semantic.deinit();
            var persistent = try self.options();
            persistent.preprocessor_cache = &capsules;
            try std.testing.expectEqualStrings(clean, try self.compile(source, persistent, &semantic));
        }
    }

    // NOTE: the IR, or the diagnostic of the compile that made none.
    pub fn compile(
        self: *Fixture,
        source: []const u8,
        preprocessor_options: crucible.Options,
        semantic: ?*crucible.SemanticCache,
    ) ![]const u8 {
        const arena = self.arena.allocator();
        const result = try crucible.compile(gpa, arena, io, self.main, source, preprocessor_options, .{
            .emit = .ir,
            .semantic_cache = semantic,
        });
        return switch (result) {
            .object => |bytes| bytes,
            .failed => |diagnostic| std.fmt.allocPrint(arena, "error {s}:{d}: {s}", .{
                diagnostic.path,
                diagnostic.line,
                diagnostic.message,
            }),
        };
    }

    fn gcc(self: *Fixture, mode: []const []const u8) !std.process.RunResult {
        const arena = self.arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ "gcc", "-std=c23", "-iquote", try self.join("quote") });
        // NOTE: GCC finds resources through `--embed-dir` alone, and Crucible through the header directories.
        try argv.append(arena, try std.fmt.allocPrint(arena, "--embed-dir={s}", .{try self.join("quote")}));
        for (self.directories) |directory| {
            try argv.appendSlice(arena, &.{ "-I", directory });
            try argv.append(arena, try std.fmt.allocPrint(arena, "--embed-dir={s}", .{directory}));
        }
        try argv.appendSlice(arena, mode);
        try argv.append(arena, self.main);
        return std.process.run(arena, io, .{ .argv = argv.items }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
    }

    // NOTE: the same tokens and dependencies as GCC, or a failure where GCC fails.
    pub fn expectGccAgrees(self: *Fixture, source: []const u8) !void {
        const arena = self.arena.allocator();
        const own = try self.observe(source);
        const dependency_file = try self.join("main.d");
        const result = try self.gcc(&.{ "-E", "-P", "-MD", "-MF", dependency_file });
        const own_failed = std.mem.find(u8, own, "\nerror ") != null or std.mem.startsWith(u8, own, "error ");
        if (result.term.success() == own_failed) {
            std.debug.print("gcc and crucible disagree on success:\n{s}\n{s}\n", .{ result.stderr, own });
            return error.TestUnexpectedResult;
        }
        if (own_failed) return;

        var ours: std.ArrayList(u8) = .empty;
        var theirs: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, own, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "pragma at ")) break;
            if (std.mem.startsWith(u8, line, "warning ")) break;
            if (std.mem.startsWith(u8, line, "depends ")) break;
            const end = std.mem.findLast(u8, line, " @") orelse continue;
            try ours.print(arena, "{s}\n", .{line[0..end]});
        }
        var pp = try crucible.Preprocessor.init(gpa, arena, io, .{});
        defer pp.deinit();
        try pp.start("gcc.i", result.stdout);
        while (true) {
            const token = try pp.next();
            if (token.kind == .end) break;
            try theirs.print(arena, "{s}\n", .{token.text});
        }
        try std.testing.expectEqualStrings(theirs.items, ours.items);
        try self.expectSameDependencies(own, dependency_file);
    }

    fn expectSameDependencies(self: *Fixture, own: []const u8, dependency_file: []const u8) !void {
        const arena = self.arena.allocator();
        const rule = try std.Io.Dir.cwd().readFileAlloc(io, dependency_file, arena, .unlimited);
        var theirs: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, rule, " \\\n");
        while (words.next()) |word| {
            if (!std.mem.startsWith(u8, word, self.root) or std.mem.eql(u8, word, self.main)) continue;
            try theirs.append(arena, word);
        }
        std.mem.sort([]const u8, theirs.items, {}, lessThan);

        var expected: std.ArrayList(u8) = .empty;
        for (theirs.items) |path| try expected.print(arena, "depends {s}\n", .{path});
        const start = std.mem.find(u8, own, "depends ") orelse own.len;
        try std.testing.expectEqualStrings(expected.items, own[start..]);
    }

    // NOTE: every warning or error of Crucible is one GCC reports on the same line of the same file.
    pub fn expectGccDiagnoses(self: *Fixture, source: []const u8) !void {
        const own = try self.observe(source);
        const result = try self.gcc(&.{"-fsyntax-only"});
        var lines = std.mem.splitScalar(u8, own, '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, "warning ") orelse
                std.mem.cutPrefix(u8, line, "error ") orelse continue;
            const location, var message = std.mem.cut(u8, rest, ": ").?;
            message = std.mem.cutPrefix(u8, message, "#warning ") orelse message;

            var found = false;
            var reported = std.mem.splitScalar(u8, result.stderr, '\n');
            while (reported.next()) |candidate| {
                const after = std.mem.cutPrefix(u8, candidate, location) orelse continue;
                if (after.len == 0 or after[0] != ':') continue;
                if (std.mem.find(u8, candidate, message) != null) found = true;
                // NOTE: GCC puts a diagnostic from a macro at its definition, then names the use.
                if (std.mem.find(u8, candidate, "in expansion of macro") != null and
                    std.mem.find(u8, result.stderr, message) != null) found = true;
            }
            if (!found) {
                std.debug.print("gcc does not report \"{s}\":\n{s}\n", .{ line, result.stderr });
                return error.TestUnexpectedResult;
            }
        }
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}
