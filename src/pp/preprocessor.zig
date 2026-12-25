const std = @import("std");
const Token = @import("token.zig").Token;
const files = @import("files.zig");
const File = files.File;
const macros_mod = @import("macro.zig");
const Macro = macros_mod.Macro;
const expand = @import("expand.zig");
const directive = @import("directive.zig");
const Identifiers = @import("../lex/identifiers.zig").Identifiers;

pub const Error = error{ PreprocessFailed, OutOfMemory, SourceTooLarge };

pub const Diagnostic = struct {
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
};

pub const Options = struct {
    // NOTE: searched by `"..."` before the system directories, and not by `<...>`.
    quote_directories: []const []const u8 = &.{},
    directories: []const []const u8 = &.{},
    // NOTE: what `__has_attribute` and `__has_builtin` answer yes to.
    attributes: []const []const u8 = &.{},
    builtins: []const []const u8 = &.{},
    predefines: []const u8 = "",
    // NOTE: seconds since 1970 behind `__DATE__` and `__TIME__`, so that output can be reproducible.
    timestamp: u64 = 0,
};

pub const Conditional = struct {
    taken: bool,
    seen_else: bool = false,
};

pub const Pragma = struct {
    // NOTE: how many tokens `next` had returned before the pragma.
    position: u64,
    tokens: []const Token,
};

pub const Include = struct {
    file: *File,
    next: usize = 0,
    // NOTE: set by `#line`, which renumbers what follows and may rename the file.
    line_offset: i64 = 0,
    name: []const u8,
    conditionals: std.ArrayList(Conditional) = .empty,
};

const max_include_depth = 200;

const SavedMacro = struct {
    id: @import("../lex/identifiers.zig").Id,
    macro: ?*Macro,
};

pub const Preprocessor = struct {
    gpa: std.mem.Allocator,
    // NOTE: holds every token, macro and file, and is freed only as a whole.
    arena: std.mem.Allocator,
    io: std.Io,
    options: Options,
    identifiers: Identifiers,
    macros: macros_mod.Table = .{},
    // NOTE: what `#pragma push_macro` set aside.
    saved_macros: std.ArrayList(SavedMacro) = .empty,
    contexts: std.ArrayList(expand.Context) = .empty,
    includes: std.ArrayList(Include) = .empty,
    loaded: std.StringHashMapUnmanaged(*File) = .empty,
    diagnostic: Diagnostic = .{},
    warnings: std.ArrayList(Diagnostic) = .empty,
    pragmas: std.ArrayList(Pragma) = .empty,
    // NOTE: the files `#embed` has read.
    embedded: std.ArrayList([]const u8) = .empty,
    returned: u64 = 0,
    counter: u32 = 0,
    file_names: std.ArrayList([]const u8) = .empty,
    // NOTE: the line of the last token read from a file.
    line: u32 = 1,

    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, options: Options) Error!Preprocessor {
        var self = Preprocessor{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .options = options,
            .identifiers = try Identifiers.init(gpa),
        };
        errdefer self.deinit();
        const builtins = [_]struct { []const u8, macros_mod.Builtin }{
            .{ "__LINE__", .line },       .{ "__FILE__", .file }, .{ "__DATE__", .date },
            .{ "__COUNTER__", .counter }, .{ "__TIME__", .time },
        };
        for (builtins) |entry| {
            const macro = try arena.create(Macro);
            macro.* = .{ .builtin = entry[1] };
            try self.macros.put(arena, try self.identifiers.intern(gpa, entry[0]), macro);
        }
        return self;
    }

    pub fn deinit(self: *Preprocessor) void {
        self.identifiers.deinit(self.gpa);
    }

    // NOTE: must be called once, before the first `next`.
    pub fn start(self: *Preprocessor, path: []const u8, bytes: []const u8) Error!void {
        try self.enterFile(try self.addFile(path, bytes, null));
        try self.enterFile(try self.addFile("<predefined>", self.options.predefines, null));
    }

    pub fn next(self: *Preprocessor) Error!Token {
        while (true) {
            var token = try self.raw();
            if (try expand.enter(self, &token)) continue;
            if (token.kind == .identifier and std.mem.eql(u8, token.text, "_Pragma")) {
                try self.pragmaOperator();
                continue;
            }
            self.returned += 1;
            return token;
        }
    }

    // NOTE: `_Pragma("...")` is the directive spelled as an operator, so its string is lexed again.
    fn pragmaOperator(self: *Preprocessor) Error!void {
        const open = try self.raw();
        const string = try self.raw();
        const close = try self.raw();
        if (!open.is(.l_paren) or string.kind != .string or !close.is(.r_paren)) {
            return self.fail(string.line, "bad _Pragma");
        }
        var text: std.ArrayList(u8) = .empty;
        const quoted = string.text[std.mem.findScalar(u8, string.text, '"').? + 1 .. string.text.len - 1];
        var at: usize = 0;
        while (at < quoted.len) : (at += 1) {
            if (quoted[at] == '\\' and at + 1 < quoted.len) at += 1;
            try text.append(self.arena, quoted[at]);
        }
        try self.addPragma(try files.tokenize(self.arena, &self.identifiers, self.gpa, text.items));
    }

    pub fn addPragma(self: *Preprocessor, tokens: []const Token) Error!void {
        try self.pragmas.append(self.arena, .{ .position = self.returned, .tokens = tokens });
    }

    pub fn raw(self: *Preprocessor) Error!Token {
        while (self.contexts.items.len > 0) {
            const context = &self.contexts.items[self.contexts.items.len - 1];
            if (context.next < context.tokens.len) {
                context.next += 1;
                return context.tokens[context.next - 1];
            }
            if (context.barrier) return .{ .kind = .end };
            if (context.macro) |macro| macro.disabled = false;
            _ = self.contexts.pop();
        }
        while (self.includes.items.len > 0) {
            const include = &self.includes.items[self.includes.items.len - 1];
            if (include.next >= include.file.tokens.len) {
                if (include.conditionals.items.len > 0) return self.fail(self.line, "unterminated conditional");
                _ = self.includes.pop();
                continue;
            }
            const token = include.file.tokens[include.next];
            include.next += 1;
            if (token.isDirectiveStart()) {
                try directive.run(self, token.line);
                // NOTE: `#embed` leaves tokens to be read before the file goes on.
                if (self.contexts.items.len > 0) return self.raw();
                continue;
            }
            var numbered = token;
            numbered.line = @intCast(@max(0, @as(i64, token.line) + include.line_offset));
            self.line = numbered.line;
            numbered.file = try self.fileIndex(include.name);
            return numbered;
        }
        return .{ .kind = .end };
    }

    fn fileIndex(self: *Preprocessor, name: []const u8) Error!u16 {
        const names = self.file_names.items;
        // NOTE: the file of the last token is the usual answer.
        var index = names.len;
        while (index > 0) : (index -= 1) {
            if (names[index - 1].ptr == name.ptr) return @intCast(index - 1);
        }
        if (names.len >= std.math.maxInt(u16)) return 0;
        try self.file_names.append(self.arena, name);
        return @intCast(names.len);
    }

    // NOTE: the token `raw` would return, unless a directive comes first.
    pub fn peek(self: *const Preprocessor) ?Token {
        var depth = self.contexts.items.len;
        while (depth > 0) : (depth -= 1) {
            const context = self.contexts.items[depth - 1];
            if (context.next < context.tokens.len) return context.tokens[context.next];
            if (context.barrier) return null;
        }
        var level = self.includes.items.len;
        while (level > 0) : (level -= 1) {
            const include = self.includes.items[level - 1];
            if (include.next >= include.file.tokens.len) continue;
            const token = include.file.tokens[include.next];
            return if (token.isDirectiveStart()) null else token;
        }
        return null;
    }

    pub fn addFile(self: *Preprocessor, path: []const u8, bytes: []const u8, directory: ?usize) Error!*File {
        const file = try self.arena.create(File);
        const tokens = try files.tokenize(self.arena, &self.identifiers, self.gpa, bytes);
        file.* = .{
            .path = path,
            .tokens = tokens,
            .directory = directory,
            .guard = files.includeGuard(tokens),
        };
        return file;
    }

    pub fn enterFile(self: *Preprocessor, file: *File) Error!void {
        if (self.includes.items.len >= max_include_depth) return self.fail(self.line, "includes nested too deeply");
        try self.includes.append(self.arena, .{ .file = file, .name = file.path });
    }

    pub fn builtinTokens(self: *Preprocessor, builtin: macros_mod.Builtin, name: Token) Error![]const Token {
        const text = switch (builtin) {
            .none => unreachable,
            .line => try std.fmt.allocPrint(self.arena, "{d}", .{name.line}),
            .counter => blk: {
                self.counter += 1;
                break :blk try std.fmt.allocPrint(self.arena, "{d}", .{self.counter - 1});
            },
            .file => blk: {
                const path = self.includes.items[self.includes.items.len - 1].name;
                break :blk try std.fmt.allocPrint(self.arena, "\"{s}\"", .{path});
            },
            .date => try self.date(),
            .time => try self.time(),
        };
        const tokens = try self.arena.alloc(Token, 1);
        const kind: @TypeOf(name.kind) = if (text[0] == '"') .string else .number;
        tokens[0] = .{ .kind = kind, .text = text, .line = name.line, .flags = .{ .after_space = name.flags.after_space } };
        return tokens;
    }

    fn date(self: *Preprocessor) Error![]const u8 {
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        const epoch = std.time.epoch.EpochSeconds{ .secs = self.options.timestamp };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        return std.fmt.allocPrint(self.arena, "\"{s} {d: >2} {d}\"", .{
            months[month_day.month.numeric() - 1],
            month_day.day_index + 1,
            year_day.year,
        });
    }

    fn time(self: *Preprocessor) Error![]const u8 {
        const epoch = std.time.epoch.EpochSeconds{ .secs = self.options.timestamp };
        const clock = epoch.getDaySeconds();
        return std.fmt.allocPrint(self.arena, "\"{d:0>2}:{d:0>2}:{d:0>2}\"", .{
            clock.getHoursIntoDay(),
            clock.getMinutesIntoHour(),
            clock.getSecondsIntoMinute(),
        });
    }

    pub fn fail(self: *Preprocessor, line: u32, message: []const u8) Error {
        const depth = self.includes.items.len;
        self.diagnostic = .{
            .path = if (depth > 0) self.includes.items[depth - 1].file.path else "",
            .line = line,
            .message = message,
        };
        return error.PreprocessFailed;
    }
};
