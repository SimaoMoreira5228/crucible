#include <crucible.h>
#include <string.h>

static int has_text(const uint8_t *data, size_t len, const char *needle) {
    size_t count = strlen(needle);
    if (count > len) return 0;
    for (size_t index = 0; index + count <= len; index++) {
        if (memcmp(data + index, needle, count) == 0) return 1;
    }
    return 0;
}

int main(void) {
    static const uint8_t source[] = "int answer(void) { return 42; }\n";
    static const uint8_t bad_source[] = "int answer( {\n";
    static const uint8_t warning_source[] = "#warning \"api warning\"\nint answer(void) { return 42; }\n";
    static const uint8_t error_source[] = "#error api failure\n";
    cr_options options = {
        .struct_size = sizeof(cr_options),
        .abi_version = CR_ABI_VERSION,
        .optimization = 0,
        .emit = CR_EMIT_OBJECT,
    };
    cr_result result = {0};
    cr_session *session = NULL;

    if (cr_session_create(&session) != CR_OK || session == NULL) return 1;
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_OK) return 2;
    if (result.data == NULL || result.data_len == 0) return 2;
    cr_result_destroy(&result);
    if (result.data != NULL || result.data_len != 0) return 3;

    options.abi_version++;
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_INVALID_ARGUMENT) {
        return 4;
    }

    options.abi_version = CR_ABI_VERSION;
    if (cr_compile(session, "bad.c", bad_source, sizeof(bad_source) - 1, &options, &result) != CR_COMPILE_ERROR) {
        return 5;
    }
    if (result.diagnostic_path == NULL || result.diagnostic_message == NULL) return 6;
    if (result.diagnostic_line == 0) return 7;
    cr_result_destroy(&result);

    if (cr_compile(session, "warn.c", warning_source, sizeof(warning_source) - 1, &options, &result) != CR_OK) {
        return 9;
    }
    if (result.warning_count != 1 || result.warnings == NULL) return 10;
    if (result.warnings[0].line != 1 || result.warnings[0].message == NULL) return 11;
    if (strstr(result.warnings[0].message, "#warning") == NULL) return 12;
    cr_result_destroy(&result);
    if (result.warning_count != 0 || result.warnings != NULL) return 13;

    if (cr_compile(session, "error.c", error_source, sizeof(error_source) - 1, &options, &result) != CR_COMPILE_ERROR) {
        return 14;
    }
    if (result.diagnostic_message == NULL || strstr(result.diagnostic_message, "api failure") == NULL) return 15;
    cr_result_destroy(&result);

    const char *invalid_directories[] = {NULL};
    options.include_dirs = invalid_directories;
    options.include_dir_count = 1;
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_INVALID_ARGUMENT) {
        return 8;
    }

    options.include_dirs = NULL;
    options.include_dir_count = 0;
    if ((cr_capabilities() & (CR_CAP_JIT | CR_CAP_INTEGRATED_IMAGE)) !=
        (CR_CAP_JIT | CR_CAP_INTEGRATED_IMAGE)) {
        return 90;
    }
    static const uint8_t jit_source[] =
        "int add(int a, int b) { return a + b; }\n"
        "int answer(void) { return 42; }\n";
    cr_jit *jit = NULL;
    if (cr_jit_compile(session, "jit.c", jit_source, sizeof(jit_source) - 1, &options, &result, &jit) != CR_OK ||
        jit == NULL) {
        return 16;
    }
    if (result.data != NULL || result.data_len != 0) return 17;
    int (*add)(int, int) = (int (*)(int, int))cr_jit_lookup(jit, "add");
    int (*answer)(void) = (int (*)(void))cr_jit_lookup(jit, "answer");
    if (add == NULL || answer == NULL || add(20, 22) != 42 || answer() != 42) return 18;
    if (cr_jit_lookup(jit, "missing") != NULL) return 19;
    if (cr_jit_lookup(NULL, "add") != NULL) return 20;
    cr_jit_destroy(jit);
    cr_jit_destroy(NULL);

    jit = (cr_jit *)1;
    if (cr_jit_compile(session, "bad_jit.c", bad_source, sizeof(bad_source) - 1, &options, &result, &jit) !=
            CR_COMPILE_ERROR ||
        jit != NULL || result.diagnostic_message == NULL) {
        return 21;
    }
    cr_result_destroy(&result);

    options.emit = CR_EMIT_PREPROCESSED;
    if (cr_jit_compile(session, "jit.c", jit_source, sizeof(jit_source) - 1, &options, &result, &jit) !=
        CR_INVALID_ARGUMENT) {
        return 22;
    }
    options.emit = CR_EMIT_OBJECT;

    static const uint8_t jit_warning_source[] =
        "#warning \"jit warning\"\nint answer(void) { return 1; }\n";
    if (cr_jit_compile(session, "warn_jit.c", jit_warning_source, sizeof(jit_warning_source) - 1, &options,
            &result, &jit) != CR_OK ||
        jit == NULL || result.warning_count != 1) {
        return 23;
    }
    int (*warned_answer)(void) = (int (*)(void))cr_jit_lookup(jit, "answer");
    if (warned_answer == NULL || warned_answer() != 1) return 24;
    cr_jit_destroy(jit);
    jit = NULL;
    cr_result_destroy(&result);

    static const uint8_t query_source[] =
        "#define N 3\n"
        "int value = N + 1;\n"
        "int add(int a, int b) { return a + b; }\n";
    if (cr_query(session, "query.c", query_source, sizeof(query_source) - 1, &options, CR_QUERY_TOKENS,
            &result) != CR_OK ||
        result.data == NULL || result.data_len == 0) {
        return 25;
    }
    if (!has_text(result.data, result.data_len, "\"kind\":\"tokens\"") ||
        !has_text(result.data, result.data_len, "\"text\":\"3\"")) {
        return 26;
    }
    cr_result_destroy(&result);

    if (cr_query(session, "query.c", query_source, sizeof(query_source) - 1, &options, CR_QUERY_AST,
            &result) != CR_OK ||
        !has_text(result.data, result.data_len, "\"tag\":\"function_definition\"")) {
        return 27;
    }
    cr_result_destroy(&result);

    if (cr_query(session, "query.c", query_source, sizeof(query_source) - 1, &options,
            (cr_query_kind)9, &result) != CR_INVALID_ARGUMENT) {
        return 28;
    }
    if (cr_query(session, "bad_query.c", bad_source, sizeof(bad_source) - 1, &options, CR_QUERY_AST,
            &result) != CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL || result.diagnostic_line == 0) {
        return 29;
    }
    cr_result_destroy(&result);

    if ((cr_capabilities() & CR_CAP_CHECK_OVERFLOW) == 0) return 30;
    static const uint8_t overflow_source[] =
        "long add(long a, long b) { return a + b; }\n";
    options.emit = CR_EMIT_IR;
    options.flags = CR_FLAG_CHECK_OVERFLOW;
    if (cr_compile(session, "checked.c", overflow_source, sizeof(overflow_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "add.trap.s")) {
        return 31;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;
    options.flags = 0;
    if (cr_compile(session, "checked.c", overflow_source, sizeof(overflow_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || has_text(result.data, result.data_len, "add.trap.s")) {
        return 32;
    }
    cr_result_destroy(&result);
    options.flags = 32;
    if (cr_compile(session, "checked.c", overflow_source, sizeof(overflow_source) - 1, &options, &result) !=
        CR_INVALID_ARGUMENT) {
        return 33;
    }
    options.flags = 0;

    if ((cr_capabilities() & (CR_CAP_CHECK_BOUNDS | CR_CAP_CHECK_NULL)) !=
        (CR_CAP_CHECK_BOUNDS | CR_CAP_CHECK_NULL)) {
        return 34;
    }
    static const uint8_t bounds_source[] =
        "long get([[ingot::bounds(2)]] int *p, int i) { return p[i] + *p; }\n";
    options.emit = CR_EMIT_IR;
    options.flags = CR_FLAG_CHECK_BOUNDS | CR_FLAG_CHECK_NULL;
    if (cr_compile(session, "bounds.c", bounds_source, sizeof(bounds_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "check.bounds") ||
        !has_text(result.data, result.data_len, "check.null")) {
        return 35;
    }
    cr_result_destroy(&result);
    static const uint8_t missing_bounds_source[] = "long bad(int *p, int i) { return p[i]; }\n";
    options.flags = CR_FLAG_CHECK_BOUNDS;
    if (cr_compile(session, "missing_bounds.c", missing_bounds_source, sizeof(missing_bounds_source) - 1,
            &options, &result) != CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL ||
        !has_text(result.diagnostic_message, strlen(result.diagnostic_message), "bounds check requires")) {
        return 36;
    }
    cr_result_destroy(&result);
    options.flags = 0;
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & CR_CAP_MUSTTAIL) == 0) return 37;
    static const uint8_t musttail_source[] =
        "long target(long x) { return x + 1; }\n"
        "long call(long x) { [[ingot::tail]] return target(x); }\n";
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "tail.c", musttail_source, sizeof(musttail_source) - 1, &options, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, " tail ")) {
        return 38;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & (CR_CAP_PRESERVE_NONE | CR_CAP_PRESERVE_MOST)) !=
        (CR_CAP_PRESERVE_NONE | CR_CAP_PRESERVE_MOST)) {
        return 39;
    }
    static const uint8_t preserve_source[] =
        "long none(long x) __attribute__((preserve_none)) { return x + 1; }\n"
        "long most(long x) __attribute__((preserve_most)) { return x + 2; }\n"
        "long call(long x) { return none(x) + most(x); }\n";
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "preserve.c", preserve_source, sizeof(preserve_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "func preserve_none @none") ||
        !has_text(result.data, result.data_len, "func preserve_most @most")) {
        return 40;
    }
    cr_result_destroy(&result);
    static const uint8_t bad_preserve_source[] = "int value __attribute__((preserve_none));\n";
    if (cr_compile(session, "bad_preserve.c", bad_preserve_source, sizeof(bad_preserve_source) - 1, &options,
            &result) != CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL ||
        !has_text(result.diagnostic_message, strlen(result.diagnostic_message), "apply only to functions")) {
        return 41;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & CR_CAP_CUSTOM_CALLCONV) == 0) return 42;
#if defined(__x86_64__)
    static const uint8_t custom_source[] =
        "#pragma ingot callconv vm x86_64 args(r12, r13) returns(rax) preserved(none)\n"
        "long add_vm(long a, long b) [[ingot::callconv(vm)]] { return a + b; }\n"
        "long call_vm(long a, long b) { return add_vm(a, b); }\n";
#elif defined(__aarch64__)
    static const uint8_t custom_source[] =
        "#pragma ingot callconv vm aarch64 args(x19, x20) returns(x0) preserved(none)\n"
        "long add_vm(long a, long b) [[ingot::callconv(vm)]] { return a + b; }\n"
        "long call_vm(long a, long b) { return add_vm(a, b); }\n";
#elif defined(__riscv)
    static const uint8_t custom_source[] =
        "#pragma ingot callconv vm riscv64 args(s1, s2) returns(a0) preserved(none)\n"
        "long add_vm(long a, long b) [[ingot::callconv(vm)]] { return a + b; }\n"
        "long call_vm(long a, long b) { return add_vm(a, b); }\n";
#endif
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "custom.c", custom_source, sizeof(custom_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "func callconv @vm @add_vm") ||
        !has_text(result.data, result.data_len, "call.i64 callconv @vm @add_vm")) {
        return 43;
    }
    cr_result_destroy(&result);
    static const uint8_t bad_custom_pragma[] = "#pragma ingot callconv vm\n";
    if (cr_compile(session, "bad_custom.c", bad_custom_pragma, sizeof(bad_custom_pragma) - 1,
            &options, &result) != CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL ||
        !has_text(result.diagnostic_message, strlen(result.diagnostic_message),
            "expected a target architecture")) {
        return 44;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & CR_CAP_SECRET) == 0) return 45;
    static const uint8_t secret_source[] =
        "[[ingot::secret]] long key[2];\n"
        "long get(long i) { return key[i] + 1; }\n";
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "secret.c", secret_source, sizeof(secret_source) - 1, &options, &result) !=
            CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "secret load.i64")) {
        return 46;
    }
    cr_result_destroy(&result);
    static const uint8_t leak_source[] =
        "long bad([[ingot::secret]] long k) {\n"
        "  if (k) return 1;\n"
        "  return 0;\n"
        "}\n";
    if (cr_compile(session, "leak.c", leak_source, sizeof(leak_source) - 1, &options, &result) !=
            CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL ||
        !has_text(result.diagnostic_message, strlen(result.diagnostic_message),
            "constant-time check failed") ||
        result.diagnostic_line != 2) {
        return 47;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & (CR_CAP_GC | CR_CAP_RUNTIME_HOOKS)) !=
        (CR_CAP_GC | CR_CAP_RUNTIME_HOOKS)) {
        return 91;
    }
    static const uint8_t gc_source[] =
        "#pragma ingot gc_strategy toy poll(toy_poll)\n"
        "typedef struct node node;\n"
        "struct node { long value; };\n"
        "[[ingot::gc_ref]] node *id([[ingot::gc_ref]] node *p) { return p; }\n"
        "long sink([[ingot::gc_ref]] node *p, long x);\n"
        "long caller([[ingot::gc_ref]] node *p) {\n"
        "    long v = p->value;\n"
        "    return sink(p, v) + p->value;\n"
        "}\n";
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "gc.c", gc_source, sizeof(gc_source) - 1, &options, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "gc \"toy\"") ||
        !has_text(result.data, result.data_len, ": ref")) {
        return 49;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;
    if (cr_compile(session, "gc.c", gc_source, sizeof(gc_source) - 1, &options, &result) != CR_OK ||
        result.data == NULL || result.data_len == 0 ||
        !has_text(result.data, result.data_len, "ingot_stackmaps")) {
        return 50;
    }
    cr_result_destroy(&result);
    static const uint8_t bad_gc_source[] =
        "#pragma ingot gc_strategy toy\n"
        "[[ingot::gc_ref]] long value;\n";
    options.emit = CR_EMIT_IR;
    if (cr_compile(session, "bad_gc.c", bad_gc_source, sizeof(bad_gc_source) - 1, &options, &result) !=
            CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL ||
        !has_text(result.diagnostic_message, strlen(result.diagnostic_message),
            "ingot::gc_ref applies only to pointer objects")) {
        return 51;
    }
    cr_result_destroy(&result);
    options.emit = CR_EMIT_OBJECT;

    if ((cr_capabilities() & CR_CAP_CANCEL) == 0) return 52;
    cr_session_cancel(session);
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_CANCELLED) {
        return 53;
    }
    if (result.data != NULL || result.diagnostic_message != NULL) return 54;
    cr_result_destroy(&result);
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_OK) {
        return 55;
    }
    cr_result_destroy(&result);
    cr_session_cancel(session);
    if (cr_query(session, "query.c", query_source, sizeof(query_source) - 1, &options, CR_QUERY_TOKENS,
            &result) != CR_CANCELLED) {
        return 56;
    }
    cr_result_destroy(&result);
    if (cr_query(session, "query.c", query_source, sizeof(query_source) - 1, &options, CR_QUERY_TOKENS,
            &result) != CR_OK || result.data == NULL) {
        return 57;
    }
    cr_result_destroy(&result);
    cr_session_cancel(session);
    cr_jit *cancelled_jit = (cr_jit *)1;
    if (cr_jit_compile(session, "jit.c", jit_source, sizeof(jit_source) - 1, &options, &result,
            &cancelled_jit) != CR_CANCELLED || cancelled_jit != NULL) {
        return 58;
    }
    cr_result_destroy(&result);
    if (cr_jit_compile(session, "jit.c", jit_source, sizeof(jit_source) - 1, &options, &result,
            &cancelled_jit) != CR_OK || cancelled_jit == NULL) {
        return 59;
    }
    cr_jit_destroy(cancelled_jit);
    static const uint8_t query_source_one[] = "int value = 1;\n";
    static const uint8_t query_source_two[] = "int value = 2;\n";
    if (cr_query(session, "invalidate.c", query_source_one, sizeof(query_source_one) - 1, &options,
            CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"1\"")) {
        return 60;
    }
    cr_result_destroy(&result);
    if (cr_query(session, "invalidate.c", query_source_two, sizeof(query_source_two) - 1, &options,
            CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"2\"")) {
        return 61;
    }
    cr_result_destroy(&result);

    if ((cr_capabilities() & CR_CAP_SNAPSHOT) == 0) return 62;
    static const uint8_t snapshot_source[] =
        "#warning \"snap warning\"\n"
        "#define N 1\n"
        "int value(void) { return N; }\n";
    static const uint8_t snapshot_source_two[] =
        "#warning \"snap warning\"\n"
        "#define N 2\n"
        "int value(void) { return N; }\n";
    cr_snapshot *snap = NULL;
    cr_snapshot *edited = NULL;
    if (cr_snapshot_update(session, "snap.c", snapshot_source, sizeof(snapshot_source) - 1, &options,
            &snap) != CR_OK ||
        snap == NULL) {
        return 63;
    }
    if (cr_snapshot_query(session, snap, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"kind\":\"tokens\"") ||
        !has_text(result.data, result.data_len, "\"text\":\"1\"") ||
        result.warning_count != 1 || result.warnings == NULL ||
        strstr(result.warnings[0].message, "snap warning") == NULL) {
        return 64;
    }
    cr_result_destroy(&result);
    if (cr_snapshot_query(session, snap, CR_QUERY_AST, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"tag\":\"function_definition\"")) {
        return 65;
    }
    cr_result_destroy(&result);
    if (cr_snapshot_query(session, snap, (cr_query_kind)9, &result) != CR_INVALID_ARGUMENT ||
        result.data != NULL) {
        return 66;
    }

    const uint8_t *one = (const uint8_t *)strstr((const char *)snapshot_source, "1");
    if (one == NULL) return 67;
    const size_t one_offset = (size_t)(one - snapshot_source);
    static const uint8_t two[] = "2";
    const cr_edit edit = {
        .start = one_offset,
        .end = one_offset + 1,
        .replacement = two,
        .replacement_len = 1,
    };
    if (cr_snapshot_apply(session, snap, &edit, 1, &edited) != CR_OK ||
        edited == NULL || edited == snap) {
        return 67;
    }
    if (cr_snapshot_query(session, snap, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"1\"") ||
        has_text(result.data, result.data_len, "\"text\":\"2\"")) {
        return 68;
    }
    cr_result_destroy(&result);
    if (cr_snapshot_query(session, edited, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"2\"")) {
        return 69;
    }
    cr_result clean = {0};
    if (cr_query(session, "snap.c", snapshot_source_two, sizeof(snapshot_source_two) - 1, &options,
            CR_QUERY_TOKENS, &clean) != CR_OK ||
        clean.data == NULL || clean.data_len != result.data_len ||
        memcmp(clean.data, result.data, result.data_len) != 0) {
        return 83;
    }
    cr_result_destroy(&clean);
    cr_result_destroy(&result);
    cr_snapshot *same = NULL;
    if (cr_snapshot_apply(session, snap, &edit, 1, &same) != CR_OK || same != edited) return 70;
    cr_snapshot_release(same);

    cr_snapshot *invalid_snapshot = (cr_snapshot *)1;
    const cr_edit invalid_edit = {
        .start = one_offset,
        .end = 1000000,
        .replacement = two,
        .replacement_len = 1,
    };
    if (cr_snapshot_apply(session, snap, &invalid_edit, 1, &invalid_snapshot) != CR_INVALID_ARGUMENT ||
        invalid_snapshot != NULL) {
        return 71;
    }

    static const uint8_t bad_snapshot_source[] = "int broken( {\n";
    cr_snapshot *bad_snapshot = NULL;
    if (cr_snapshot_update(session, "bad_snap.c", bad_snapshot_source, sizeof(bad_snapshot_source) - 1,
            &options, &bad_snapshot) != CR_OK ||
        bad_snapshot == NULL) {
        return 72;
    }
    if (cr_snapshot_query(session, bad_snapshot, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL) {
        return 73;
    }
    cr_result_destroy(&result);
    if (cr_snapshot_query(session, bad_snapshot, CR_QUERY_AST, &result) != CR_COMPILE_ERROR ||
        result.diagnostic_message == NULL || result.diagnostic_line == 0) {
        return 74;
    }
    cr_result_destroy(&result);
    cr_snapshot_release(bad_snapshot);

    uint8_t churn_source[] = "int x = 0;\n";
    for (int index = 1; index <= 9; index++) {
        churn_source[8] = (uint8_t)('0' + index);
        cr_snapshot *next = NULL;
        if (cr_snapshot_update(session, "churn.c", churn_source, sizeof(churn_source) - 1, &options,
                &next) != CR_OK ||
            next == NULL) {
            return 75;
        }
        cr_snapshot_release(next);
    }
    if (cr_snapshot_query(session, snap, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"1\"")) {
        return 76;
    }
    cr_result_destroy(&result);

    cr_session_cancel(session);
    if (cr_snapshot_query(session, edited, CR_QUERY_TOKENS, &result) != CR_CANCELLED ||
        result.data != NULL) {
        return 77;
    }
    cr_result_destroy(&result);
    if (cr_snapshot_query(session, edited, CR_QUERY_TOKENS, &result) != CR_OK ||
        result.data == NULL || !has_text(result.data, result.data_len, "\"text\":\"2\"")) {
        return 78;
    }
    cr_result_destroy(&result);

    invalid_snapshot = (cr_snapshot *)1;
    if (cr_snapshot_update(session, "null.c", NULL, 1, &options, &invalid_snapshot) != CR_INVALID_ARGUMENT ||
        invalid_snapshot != NULL) {
        return 79;
    }
    invalid_snapshot = (cr_snapshot *)1;
    if (cr_snapshot_apply(session, snap, NULL, 1, &invalid_snapshot) != CR_INVALID_ARGUMENT ||
        invalid_snapshot != NULL) {
        return 80;
    }
    invalid_snapshot = (cr_snapshot *)1;
    if (cr_snapshot_apply(session, NULL, &edit, 1, &invalid_snapshot) != CR_INVALID_ARGUMENT ||
        invalid_snapshot != NULL) {
        return 81;
    }
    if (cr_snapshot_query(session, NULL, CR_QUERY_TOKENS, &result) != CR_INVALID_ARGUMENT) return 82;
    cr_result_destroy(&result);
    cr_snapshot_release(snap);
    cr_snapshot_release(edited);
    cr_snapshot_release(NULL);

    cr_session_cancel(NULL);

    cr_session_destroy(session);
    return 0;
}
