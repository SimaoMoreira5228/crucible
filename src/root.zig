pub const token = @import("lex/token.zig");
pub const Source = @import("lex/source.zig").Source;
pub const Scanner = @import("lex/scanner.zig").Scanner;
pub const Identifiers = @import("lex/identifiers.zig").Identifiers;
pub const Keyword = @import("lex/identifiers.zig").Keyword;
pub const LexicalCache = @import("lex/cache.zig").LexicalCache;
pub const Capsule = @import("pp/capsule.zig").Capsule;
pub const CapsuleEvent = @import("pp/capsule.zig").Event;
pub const CapsuleCache = @import("pp/capsule.zig").Cache;
pub const IncludeProbe = @import("pp/preprocessor.zig").IncludeProbe;
pub const Preprocessor = @import("pp/preprocessor.zig").Preprocessor;
pub const Options = @import("pp/preprocessor.zig").Options;
pub const Parser = @import("parse/parser.zig").Parser;
pub const SemanticCache = @import("parse/capsule.zig").Cache;
pub const ast = @import("parse/ast.zig");
pub const Token = @import("pp/token.zig").Token;
pub const Cancel = @import("cancel.zig").Cancel;
pub const Cancellation = @import("cancel.zig").Cancellation;
pub const compile = @import("compile.zig").compile;
pub const compileJit = @import("compile.zig").compileJit;
pub const Jit = @import("compile.zig").Jit;
pub const JitResult = @import("compile.zig").JitResult;
pub const Result = @import("compile.zig").Result;
pub const Diagnostic = @import("compile.zig").Diagnostic;
pub const QueryKind = @import("query.zig").Kind;
pub const QueryResult = @import("query.zig").QueryResult;
pub const query = @import("query.zig").query;
pub const QueryCache = @import("query_cache.zig").Cache;
pub const QueryCacheLimits = @import("query_cache.zig").Limits;
pub const QueryCacheStats = @import("query_cache.zig").Stats;
pub const QueryStoreLimits = @import("query_store.zig").Limits;
pub const Snapshot = @import("tooling.zig").Snapshot;
pub const SnapshotQueryView = @import("tooling.zig").QueryView;
pub const SnapshotLimits = @import("tooling.zig").Limits;
pub const SnapshotEdit = @import("tooling.zig").Edit;
pub const SnapshotChange = @import("tooling.zig").Change;
pub const SnapshotStore = @import("tooling.zig").Store;
pub const LspServer = @import("lsp.zig").Server;
pub const LspConfig = @import("lsp.zig").Config;
pub const LspLimits = @import("lsp.zig").Limits;
pub const LspStats = @import("lsp.zig").Stats;
pub const LspTransport = @import("lsp/transport.zig");
pub const LspSession = @import("lsp/session.zig").Session;
pub const LspFrameOutcome = @import("lsp/session.zig").FrameOutcome;
pub const LspDaemon = @import("lsp/daemon.zig");
pub const Warning = @import("compile.zig").Warning;
pub const Emit = @import("compile.zig").Emit;
pub const Settings = @import("compile.zig").Settings;
pub const SseLevel = @import("compile.zig").SseLevel;
pub const Visibility = @import("compile.zig").Visibility;

// NOTE: differs between any two builds that could compile differently. Every cache entry is bound to it.
pub const build_id = @import("build_id").hash;

pub const api_abi_version: u32 = 2;

pub const capability = struct {
    pub const check_overflow: u32 = 1;
    pub const check_bounds: u32 = 2;
    pub const check_null: u32 = 4;
    pub const musttail: u32 = 8;
    pub const preserve_none: u32 = 16;
    pub const preserve_most: u32 = 32;
    pub const custom_callconv: u32 = 64;
    pub const secret: u32 = 128;
    pub const gc: u32 = 256;
    pub const cancel: u32 = 512;
    pub const snapshot: u32 = 1024;
    pub const jit: u32 = 2048;
    pub const runtime_hooks: u32 = 4096;
    pub const integrated_image: u32 = 8192;
};

pub fn capabilities() u32 {
    return capability.check_overflow |
        capability.check_bounds |
        capability.check_null |
        capability.musttail |
        capability.preserve_none |
        capability.preserve_most |
        capability.custom_callconv |
        capability.secret |
        capability.gc |
        capability.cancel |
        capability.snapshot |
        capability.jit |
        capability.runtime_hooks |
        capability.integrated_image;
}
pub const image = @import("link/image.zig");
