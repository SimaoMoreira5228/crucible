const lex = @import("../lex/token.zig");
const Id = @import("../lex/identifiers.zig").Id;

pub const Flags = packed struct(u8) {
    starts_line: bool = false,
    after_space: bool = false,
    // NOTE: set once a macro's name is met while it is being expanded, and kept from then on.
    no_expand: bool = false,
    _: u5 = 0,
};

pub const Token = struct {
    kind: lex.Kind,
    punctuator: lex.Punctuator = .none,
    flags: Flags = .{},
    // NOTE: meaningful for identifiers only.
    id: Id = undefined,
    text: []const u8 = "",
    line: u32 = 0,
    // NOTE: an index into the preprocessor's file names.
    file: u16 = 0,

    pub fn is(self: Token, punctuator: lex.Punctuator) bool {
        return self.kind == .punctuator and self.punctuator == punctuator;
    }

    pub fn isDirectiveStart(self: Token) bool {
        return self.flags.starts_line and self.is(.hash);
    }
};
