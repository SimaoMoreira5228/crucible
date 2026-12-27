const std = @import("std");
const Token = @import("token.zig").Token;
const files = @import("files.zig");
const File = files.File;
const macros_mod = @import("macro.zig");
const Macro = macros_mod.Macro;
const expand = @import("expand.zig");
const directive = @import("directive.zig");
const pragma_mod = @import("pragma.zig");
const Identifiers = @import("../lex/identifiers.zig").Identifiers;
const LexicalCache = @import("../lex/cache.zig").LexicalCache;
const capsule = @import("capsule.zig");
const include_search = @import("include.zig");
const cancel_mod = @import("../cancel.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{ PreprocessFailed, OutOfMemory, SourceTooLarge, Cancelled };

pub const Diagnostic = struct {
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
};

pub const IncludeProbe = struct {
    name: []const u8,
    angled: bool,
    next: bool,
    found: bool,
    from_path: []const u8,
    from_directory: ?usize,
    resolved_path: ?[]const u8,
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
    // NOTE: shared raw-token cache for included files; its lifetime must exceed every compile using it.
    cache: ?*LexicalCache = null,
    // NOTE: shared validated preprocessing capsules; its lifetime must exceed every compile using it.
    preprocessor_cache: ?*capsule.Cache = null,
    cancel: ?cancel_mod.Cancellation = null,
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

    pub fn shownLine(self: Include, line: u32) u32 {
        return @intCast(@max(0, @as(i64, line) + self.line_offset));
    }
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
    // NOTE: the token lists of the macro expansion being read. Text they name is in `arena`.
    expansion: std.heap.ArenaAllocator,
    includes: std.ArrayList(Include) = .empty,
    loaded: std.StringHashMapUnmanaged(*File) = .empty,
    diagnostic: Diagnostic = .{},
    warnings: std.ArrayList(Diagnostic) = .empty,
    pragmas: std.ArrayList(Pragma) = .empty,
    probes: std.ArrayList(IncludeProbe) = .empty,
    // NOTE: the names `#pragma GCC poison` forbids.
    poisoned: std.AutoHashMapUnmanaged(@import("../lex/identifiers.zig").Id, void) = .empty,
    // NOTE: the include depth whose end a macro invocation may not read past, or 0.
    argument_floor: usize = 0,
    // NOTE: the files `#embed` has read.
    embedded: std.ArrayList([]const u8) = .empty,
    returned: u64 = 0,
    counter: u32 = 0,
    file_names: std.ArrayList([]const u8) = .empty,
    // NOTE: the line of the last token read from a file.
    line: u32 = 1,
    trace: ?*capsule.Recorder = null,
    capsule_stop_depth: ?usize = null,

    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, options: Options) Error!Preprocessor {
        var self = Preprocessor{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .options = options,
            .identifiers = try Identifiers.init(gpa),
            .expansion = .init(gpa),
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
        self.expansion.deinit();
    }

    // NOTE: must be called once, before the first `next`.
    pub fn start(self: *Preprocessor, path: []const u8, bytes: []const u8) Error!void {
        try self.enterFile(try self.addFile(path, bytes, null));
        try self.enterFile(try self.addFile("<predefined>", self.options.predefines, null));
    }

    pub fn next(self: *Preprocessor) Error!Token {
        while (true) {
            if (self.options.cancel) |cancel| try cancel.check();
            var token = try self.raw();
            if (token.kind == .end) return token;
            if (try expand.enter(self, &token)) continue;
            if (self.trace != null and token.kind == .identifier and capsule.tokenForbidden(token.text)) {
                self.trace.?.valid = false;
            }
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
        const tokens = try self.arena.dupe(Token, try files.tokenize(self.arena, &self.identifiers, self.gpa, text.items));
        for (tokens) |*token| {
            token.line = string.line;
            token.file = string.file;
        }
        try pragma_mod.run(self, tokens);
    }

    pub fn addPragma(self: *Preprocessor, tokens: []const Token) Error!void {
        try self.pragmas.append(self.arena, .{ .position = self.returned, .tokens = tokens });
    }

    pub fn raw(self: *Preprocessor) Error!Token {
        if (self.options.cancel) |cancel| try cancel.check();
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
                if (self.includes.items.len == self.argument_floor) return .{ .kind = .end };
                _ = self.includes.pop();
                if (self.capsule_stop_depth) |depth| {
                    if (self.includes.items.len == depth) return .{ .kind = .end };
                }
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
            numbered.line = include.shownLine(token.line);
            self.line = numbered.line;
            if (self.poisoned.count() != 0) try pragma_mod.checkPoisoned(self, token, numbered.line);
            numbered.file = try self.fileIndex(include.name);
            return numbered;
        }
        return .{ .kind = .end };
    }

    pub fn fileIndex(self: *Preprocessor, name: []const u8) Error!u16 {
        const names = self.file_names.items;
        // NOTE: the file of the last token is the usual answer.
        var index = names.len;
        while (index > 0) : (index -= 1) {
            if (names[index - 1].ptr == name.ptr or std.mem.eql(u8, names[index - 1], name)) {
                return @intCast(index - 1);
            }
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
        if (self.includes.items.len == 0) return null;
        const include = self.includes.items[self.includes.items.len - 1];
        if (include.next >= include.file.tokens.len) return null;
        const token = include.file.tokens[include.next];
        return if (token.isDirectiveStart()) null else token;
    }

    pub fn addFile(self: *Preprocessor, path: []const u8, bytes: []const u8, directory: ?usize) Error!*File {
        return self.addFileMode(path, bytes, directory, false);
    }

    pub fn addCachedFile(self: *Preprocessor, path: []const u8, bytes: []const u8, directory: ?usize) Error!*File {
        return self.addFileMode(path, bytes, directory, true);
    }

    fn addFileMode(
        self: *Preprocessor,
        path: []const u8,
        bytes: []const u8,
        directory: ?usize,
        cacheable: bool,
    ) Error!*File {
        const file = try self.arena.create(File);
        const tokens = if (cacheable and self.options.cache != null)
            try self.options.cache.?.bindTokens(self.arena, &self.identifiers, self.gpa, bytes)
        else
            try files.tokenize(self.arena, &self.identifiers, self.gpa, bytes);
        var content_id = std.mem.zeroes([32]u8);
        if (self.options.preprocessor_cache != null) Sha256.hash(bytes, &content_id, .{});
        file.* = .{
            .path = path,
            .tokens = tokens,
            .content_id = content_id,
            .directory = directory,
            .guard = files.includeGuard(tokens),
        };
        return file;
    }

    pub fn enterFile(self: *Preprocessor, file: *File) Error!void {
        if (self.includes.items.len >= max_include_depth) return self.fail(self.line, "includes nested too deeply");
        try self.includes.append(self.arena, .{ .file = file, .name = file.path });
    }

    pub fn enterIncludedFile(self: *Preprocessor, file: *File) Error!void {
        // NOTE: replayed tokens would escape the check for poisoned names.
        if (self.options.preprocessor_cache != null and self.poisoned.count() == 0 and capsule.eligible(file.tokens)) {
            return self.processCapsule(file);
        }
        return self.enterFile(file);
    }

    fn processCapsule(self: *Preprocessor, file: *File) Error!void {
        const cache = self.options.preprocessor_cache.?;
        if (try self.replayCapsule(cache, file)) return;

        var recorder = capsule.Recorder{};
        defer recorder.deinit(self.gpa);
        var emitted: std.ArrayList(Token) = .empty;
        defer emitted.deinit(self.gpa);
        const returned = self.returned;
        const previous_trace = self.trace;
        const previous_stop = self.capsule_stop_depth;
        self.trace = &recorder;
        self.capsule_stop_depth = self.includes.items.len;
        defer {
            self.trace = previous_trace;
            self.capsule_stop_depth = previous_stop;
        }
        try self.enterFile(file);
        // NOTE: when recording stops early, what is left of the file is read as usual.
        while (recorder.valid) {
            var token = try self.next();
            if (token.kind == .end) break;
            token.flags.no_expand = true;
            try emitted.append(self.gpa, token);
            if (recorder.events.items.len + emitted.items.len > capsule.max_events) recorder.valid = false;
        }
        // NOTE: the tokens are read again from the queue, which counts them then.
        self.returned = returned;
        if (emitted.items.len > 0) {
            try self.contexts.append(self.arena, .{ .tokens = try self.arena.dupe(Token, emitted.items) });
        }
        if (!recorder.valid) {
            cache.recordMiss();
            return;
        }
        for (emitted.items) |token| {
            try recorder.events.append(self.gpa, .{ .emit_token = .{
                .kind = token.kind,
                .punctuator = token.punctuator,
                .flags = token.flags,
                .text = token.text,
                .line = token.line,
                .file = if (token.file < self.file_names.items.len) self.file_names.items[token.file] else "",
            } });
        }
        try cache.store(file.content_id, file.path, recorder.events.items);
    }

    pub fn lookupMacro(self: *Preprocessor, id: @import("../lex/identifiers.zig").Id) Error!?*Macro {
        const found = self.macros.get(id);
        if (self.trace) |rec| {
            if (!rec.valid or (try rec.seen.getOrPut(self.gpa, id)).found_existing) return found;
            const template: ?capsule.MacroTemplate = if (found) |macro| try self.snapshotMacro(macro) else null;
            if (template) |value| {
                if (capsule.templateHasForbiddenBuiltin(value)) rec.valid = false;
            }
            try rec.events.append(self.gpa, .{ .observe_macro = .{
                .name = self.identifiers.name(id),
                .value = template,
            } });
        }
        return found;
    }

    pub fn writeMacro(self: *Preprocessor, id: @import("../lex/identifiers.zig").Id, macro: ?*Macro) Error!void {
        try self.macros.put(self.arena, id, macro);
        if (self.trace) |rec| {
            if (!rec.valid) return;
            try rec.seen.put(self.gpa, id, {});
            const template: ?capsule.MacroTemplate = if (macro) |found| try self.snapshotMacro(found) else null;
            if (template) |value| {
                if (capsule.templateHasForbiddenBuiltin(value)) rec.valid = false;
            }
            try rec.events.append(self.gpa, .{ .write_macro = .{
                .name = self.identifiers.name(id),
                .value = template,
            } });
        }
    }

    pub fn addWarning(self: *Preprocessor, path: []const u8, line: u32, message: []const u8) Error!void {
        try self.warnings.append(self.arena, .{ .path = path, .line = line, .message = message });
        if (self.trace) |rec| {
            try rec.events.append(self.gpa, .{ .warning = .{
                .path = path,
                .line = line,
                .message = message,
            } });
        }
    }

    pub fn observeInclude(
        self: *Preprocessor,
        name: []const u8,
        angled: bool,
        next_search: bool,
        found: bool,
        from_path: []const u8,
        from_directory: ?usize,
        resolved: ?*File,
    ) Error!void {
        try self.probes.append(self.arena, .{
            .name = name,
            .angled = angled,
            .next = next_search,
            .found = found,
            .from_path = from_path,
            .from_directory = from_directory,
            .resolved_path = if (resolved) |file| file.path else null,
        });
        if (self.trace) |rec| {
            try rec.events.append(self.gpa, .{ .observe_include = .{
                .name = name,
                .angled = angled,
                .next = next_search,
                .found = found,
                .from_path = from_path,
                .from_directory = from_directory,
                .resolved_path = if (resolved) |file| file.path else null,
                .content_id = if (resolved) |file| file.content_id else null,
            } });
        }
    }

    fn snapshotMacro(self: *Preprocessor, macro: *const Macro) Error!capsule.MacroTemplate {
        const body = try self.arena.alloc(capsule.TemplateToken, macro.body.len);
        for (macro.body, body) |token, *saved| {
            saved.* = .{
                .kind = token.kind,
                .punctuator = token.punctuator,
                .flags = token.flags,
                .text = token.text,
                .line = token.line,
            };
        }
        const parameters = try self.arena.alloc([]const u8, macro.parameters.len);
        for (macro.parameters, parameters) |id, *name| name.* = self.identifiers.name(id);
        return .{
            .body = body,
            .parameters = parameters,
            .function_like = macro.function_like,
            .variadic = macro.variadic,
            .builtin = macro.builtin,
        };
    }

    fn templateMatches(self: *const Preprocessor, macro: *const Macro, expected: *const capsule.MacroTemplate) bool {
        if (macro.function_like != expected.function_like or
            macro.variadic != expected.variadic or
            macro.builtin != expected.builtin or
            macro.parameters.len != expected.parameters.len or
            macro.body.len != expected.body.len)
        {
            return false;
        }
        for (macro.parameters, expected.parameters) |id, name| {
            if (!std.mem.eql(u8, self.identifiers.name(id), name)) return false;
        }
        for (macro.body, expected.body) |token, saved| {
            if (token.kind != saved.kind or
                token.punctuator != saved.punctuator or
                !std.meta.eql(token.flags, saved.flags) or
                token.line != saved.line or
                !std.mem.eql(u8, token.text, saved.text))
            {
                return false;
            }
        }
        return true;
    }

    fn templatesEqual(a: ?capsule.MacroTemplate, b: ?capsule.MacroTemplate) bool {
        if (a == null or b == null) return a == null and b == null;
        const first = a.?;
        const second = b.?;
        if (first.function_like != second.function_like or
            first.variadic != second.variadic or
            first.builtin != second.builtin or
            first.parameters.len != second.parameters.len or
            first.body.len != second.body.len)
        {
            return false;
        }
        for (first.parameters, second.parameters) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
        for (first.body, second.body) |x, y| {
            if (x.kind != y.kind or x.punctuator != y.punctuator or
                !std.meta.eql(x.flags, y.flags) or x.line != y.line or
                !std.mem.eql(u8, x.text, y.text))
            {
                return false;
            }
        }
        return true;
    }

    fn replayCapsule(self: *Preprocessor, cache: *capsule.Cache, file: *File) Error!bool {
        const candidates = try cache.candidates(self.arena, file.content_id);
        for (candidates) |candidate| {
            if (!std.mem.eql(u8, candidate.path, file.path)) continue;
            if (!try self.validateCapsule(candidate)) continue;
            try self.applyCapsule(candidate);
            cache.recordHit();
            return true;
        }
        return false;
    }

    fn validateCapsule(self: *Preprocessor, candidate: *const capsule.Capsule) Error!bool {
        var overlay: std.AutoHashMapUnmanaged(@import("../lex/identifiers.zig").Id, ?capsule.MacroTemplate) = .empty;
        defer overlay.deinit(self.arena);

        for (candidate.events) |event| {
            switch (event) {
                .observe_macro => |observation| {
                    const id = try self.identifiers.intern(self.gpa, observation.name);
                    if (overlay.get(id)) |pending| {
                        if (!templatesEqual(pending, observation.value)) return false;
                    } else if (self.macros.get(id)) |macro| {
                        const expected = observation.value orelse return false;
                        if (!self.templateMatches(macro, &expected)) return false;
                    } else if (observation.value != null) {
                        return false;
                    }
                },
                .write_macro => |write| {
                    const id = try self.identifiers.intern(self.gpa, write.name);
                    try overlay.put(self.arena, id, write.value);
                },
                .observe_include => |include| {
                    const resolved = try include_search.resolveFrom(
                        self,
                        include.from_path,
                        include.from_directory,
                        include.name,
                        include.angled,
                        include.next,
                    );
                    if ((resolved != null) != include.found) return false;
                    if (resolved) |file| {
                        if (include.resolved_path == null or
                            !std.mem.eql(u8, file.path, include.resolved_path.?) or
                            include.content_id == null or
                            !std.mem.eql(u8, &file.content_id, &include.content_id.?))
                        {
                            return false;
                        }
                    }
                    try self.probes.append(self.arena, .{
                        .name = include.name,
                        .angled = include.angled,
                        .next = include.next,
                        .found = include.found,
                        .from_path = include.from_path,
                        .from_directory = include.from_directory,
                        .resolved_path = if (resolved) |file| file.path else null,
                    });
                },
                .emit_token, .warning => {},
            }
        }
        return true;
    }

    fn queueEmitted(self: *Preprocessor, events: []const capsule.Event) Error!void {
        var count: usize = 0;
        for (events) |event| {
            if (event == .emit_token) count += 1;
        }
        if (count == 0) return;

        const emitted = try self.arena.alloc(Token, count);
        var index: usize = 0;
        for (events) |event| {
            if (event != .emit_token) continue;
            const saved = event.emit_token;
            var flags = saved.flags;
            flags.no_expand = true;
            emitted[index] = .{
                .kind = saved.kind,
                .punctuator = saved.punctuator,
                .flags = flags,
                .text = saved.text,
                .line = saved.line,
                .file = try self.fileIndex(saved.file),
            };
            if (saved.kind == .identifier) {
                emitted[index].id = try self.identifiers.intern(self.gpa, saved.text);
            }
            index += 1;
        }
        try self.contexts.append(self.arena, .{ .tokens = emitted });
    }

    fn applyCapsule(self: *Preprocessor, candidate: *const capsule.Capsule) Error!void {
        for (candidate.events) |event| {
            switch (event) {
                .observe_macro, .observe_include, .emit_token => {},
                .write_macro => |write| {
                    const id = try self.identifiers.intern(self.gpa, write.name);
                    if (write.value) |value| {
                        const body = try self.arena.alloc(Token, value.body.len);
                        for (value.body, body) |saved, *token| {
                            token.* = .{
                                .kind = saved.kind,
                                .punctuator = saved.punctuator,
                                .flags = saved.flags,
                                .text = saved.text,
                                .line = saved.line,
                            };
                            if (saved.kind == .identifier) {
                                token.id = try self.identifiers.intern(self.gpa, saved.text);
                            }
                        }
                        const parameters = try self.arena.alloc(@import("../lex/identifiers.zig").Id, value.parameters.len);
                        for (value.parameters, parameters) |name, *parameter| {
                            parameter.* = try self.identifiers.intern(self.gpa, name);
                        }
                        const macro = try self.arena.create(Macro);
                        macro.* = .{
                            .body = body,
                            .parameters = parameters,
                            .function_like = value.function_like,
                            .variadic = value.variadic,
                            .builtin = value.builtin,
                        };
                        try self.macros.put(self.arena, id, macro);
                    } else {
                        try self.macros.put(self.arena, id, null);
                    }
                },
                .warning => |warning| {
                    try self.warnings.append(self.arena, .{
                        .path = warning.path,
                        .line = warning.line,
                        .message = warning.message,
                    });
                },
            }
        }
        try self.queueEmitted(candidate.events);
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
            .path = if (depth > 0) self.includes.items[depth - 1].name else "",
            .line = line,
            .message = message,
        };
        return error.PreprocessFailed;
    }
};
