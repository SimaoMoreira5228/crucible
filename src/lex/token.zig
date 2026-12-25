pub const Kind = enum(u8) {
    identifier,
    // NOTE: a preprocessing number, which includes spellings that are no valid constant.
    number,
    character,
    string,
    punctuator,
    // NOTE: a byte that starts no token. It is only an error if it survives preprocessing.
    other,
    unterminated_character,
    unterminated_string,
    unterminated_comment,
    end,
};

pub const Punctuator = enum(u8) {
    none,
    l_bracket,
    r_bracket,
    l_paren,
    r_paren,
    l_brace,
    r_brace,
    period,
    arrow,
    plus_plus,
    minus_minus,
    amp,
    star,
    plus,
    minus,
    tilde,
    bang,
    slash,
    percent,
    less_less,
    greater_greater,
    less,
    greater,
    less_equal,
    greater_equal,
    equal_equal,
    bang_equal,
    caret,
    pipe,
    amp_amp,
    pipe_pipe,
    question,
    colon,
    colon_colon,
    semicolon,
    ellipsis,
    equal,
    star_equal,
    slash_equal,
    percent_equal,
    plus_equal,
    minus_equal,
    less_less_equal,
    greater_greater_equal,
    amp_equal,
    caret_equal,
    pipe_equal,
    comma,
    hash,
    hash_hash,
};

pub const Flags = packed struct(u8) {
    // NOTE: only the first token of a line can begin a directive.
    starts_line: bool = false,
    // NOTE: stringizing and function-like macro definitions depend on this.
    after_space: bool = false,
    _: u6 = 0,
};

pub const Token = struct {
    // NOTE: both count bytes of the spliced text, not of the file.
    offset: u32,
    len: u32,
    kind: Kind,
    punctuator: Punctuator = .none,
    flags: Flags = .{},
};
