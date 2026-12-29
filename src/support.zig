// NOTE: what `__has_attribute` and `__has_builtin` answer yes to. Hints that are safe to ignore count, since a
// program that asks only wants to know whether writing them is an error.
pub const attributes = [_][]const u8{
    "packed",        "aligned",  "mode",      "weak", "common",     "unused",             "used",       "noinline",
    "always_inline", "noreturn", "format",    "pure", "const",      "nonnull",            "nothrow",    "malloc",
    "cold",          "hot",      "nodiscard", "leaf", "deprecated", "warn_unused_result", "visibility", "fallthrough",
    "maybe_unused",
};

pub const builtins = [_][]const u8{
    "__builtin_expect",          "__builtin_constant_p",      "__builtin_unreachable",     "__builtin_trap",
    "__builtin_clz",             "__builtin_clzl",            "__builtin_clzll",           "__builtin_ctz",
    "__builtin_ctzl",            "__builtin_ctzll",           "__builtin_popcount",        "__builtin_popcountl",
    "__builtin_popcountll",      "__builtin_ffs",             "__builtin_ffsl",            "__builtin_ffsll",
    "__builtin_bswap16",         "__builtin_bswap32",         "__builtin_bswap64",         "__builtin_add_overflow",
    "__builtin_sub_overflow",    "__builtin_mul_overflow",    "__builtin_sadd_overflow",   "__builtin_saddl_overflow",
    "__builtin_saddll_overflow", "__builtin_ssub_overflow",   "__builtin_ssubl_overflow",  "__builtin_ssubll_overflow",
    "__builtin_smul_overflow",   "__builtin_smull_overflow",  "__builtin_smulll_overflow", "__builtin_uadd_overflow",
    "__builtin_uaddl_overflow",  "__builtin_uaddll_overflow", "__builtin_usub_overflow",   "__builtin_usubl_overflow",
    "__builtin_usubll_overflow", "__builtin_umul_overflow",   "__builtin_umull_overflow",  "__builtin_umulll_overflow",
    "__builtin_offsetof",        "__builtin_va_start",        "__builtin_va_end",          "__builtin_va_arg",
    "__builtin_va_copy",         "__builtin_choose_expr",     "__builtin_tgmath",          "__builtin_complex",
    "__builtin_creal",           "__builtin_crealf",          "__builtin_cimag",           "__builtin_cimagf",
    "__builtin_conj",            "__builtin_conjf",           "__builtin_memcpy",          "__builtin_memmove",
    "__builtin_memset",          "__builtin_memcmp",          "__builtin_strlen",          "__builtin_strcmp",
    "__builtin_prefetch",        "__builtin_inf",             "__builtin_nan",             "__builtin_types_compatible_p",
    "__builtin_alloca",          "__builtin_isnan",           "__builtin_isinf",           "__builtin_isinf_sign",
    "__builtin_isfinite",        "__builtin_isnormal",        "__builtin_signbit",         "__builtin_fpclassify",
    "__builtin_isgreater",       "__builtin_isless",          "__builtin_islessgreater",   "__builtin_isunordered",
    "__builtin_shufflevector",   "__builtin_shuffle",         "__builtin_cpu_supports",    "__builtin_isgreaterequal",
    "__builtin_islessequal",     "__builtin_frame_address",
};
