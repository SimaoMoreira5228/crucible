#include <crucible.h>

int main(void) {
    static const uint8_t source[] = "int answer(void) { return 42; }\n";
    static const uint8_t bad_source[] = "int answer( {\n";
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

    const char *invalid_directories[] = {NULL};
    options.include_dirs = invalid_directories;
    options.include_dir_count = 1;
    if (cr_compile(session, "api.c", source, sizeof(source) - 1, &options, &result) != CR_INVALID_ARGUMENT) {
        return 8;
    }
    cr_session_destroy(session);
    return 0;
}
