#ifndef CRUCIBLE_H
#define CRUCIBLE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum cr_status {
    CR_OK = 0,
    CR_INVALID_ARGUMENT = 1,
    CR_OUT_OF_MEMORY = 2,
    CR_COMPILE_ERROR = 3,
    CR_CANCELLED = 4
} cr_status;

typedef enum cr_emit {
    CR_EMIT_OBJECT = 0,
    CR_EMIT_IR = 1,
    CR_EMIT_PREPROCESSED = 2
} cr_emit;

enum {
    CR_FLAG_PIC = 1,
    CR_FLAG_DEBUG = 2,
    CR_FLAG_CHECK_OVERFLOW = 4,
    CR_FLAG_CHECK_BOUNDS = 8,
    CR_FLAG_CHECK_NULL = 16
};

enum {
    CR_CAP_CHECK_OVERFLOW = 1,
    CR_CAP_CHECK_BOUNDS = 2,
    CR_CAP_CHECK_NULL = 4,
    CR_CAP_MUSTTAIL = 8,
    CR_CAP_PRESERVE_NONE = 16,
    CR_CAP_PRESERVE_MOST = 32,
    CR_CAP_CUSTOM_CALLCONV = 64,
    CR_CAP_SECRET = 128,
    CR_CAP_GC = 256,
    CR_CAP_CANCEL = 512,
    CR_CAP_SNAPSHOT = 1024,
    CR_CAP_JIT = 2048,
    CR_CAP_RUNTIME_HOOKS = 4096,
    CR_CAP_INTEGRATED_IMAGE = 8192
};

typedef struct cr_options {
    uint32_t struct_size;
    uint32_t abi_version;
    uint8_t optimization;
    uint8_t emit;
    uint16_t flags;
    const char *const *include_dirs;
    size_t include_dir_count;
} cr_options;

typedef struct cr_session cr_session;
typedef struct cr_snapshot cr_snapshot;
typedef struct cr_jit cr_jit;

typedef struct cr_edit {
    size_t start;
    size_t end;
    const uint8_t *replacement;
    size_t replacement_len;
} cr_edit;

typedef enum cr_query_kind {
    CR_QUERY_TOKENS = 0,
    CR_QUERY_AST = 1
} cr_query_kind;

typedef struct cr_warning {
    char *path;
    uint32_t line;
    char *message;
} cr_warning;

typedef struct cr_result {
    uint8_t *data;
    size_t data_len;
    char *diagnostic_path;
    uint32_t diagnostic_line;
    char *diagnostic_message;
    cr_warning *warnings;
    size_t warning_count;
} cr_result;

#define CR_ABI_VERSION 2u

uint32_t cr_capabilities(void);

cr_status cr_session_create(cr_session **output);
/* Cancels an in-flight or next compile/query/JIT/snapshot query request. */
void cr_session_cancel(cr_session *session);

/* Calls using one session must be sequential, except cr_session_cancel. */
cr_status cr_compile(
    cr_session *session,
    const char *path,
    const uint8_t *source,
    size_t source_len,
    const cr_options *options,
    cr_result *output);

/* Query results are deterministic JSON bytes in result.data. */
cr_status cr_query(
    cr_session *session,
    const char *path,
    const uint8_t *source,
    size_t source_len,
    const cr_options *options,
    cr_query_kind kind,
    cr_result *output);

/* Snapshot calls except release require the creating session to stay alive. */
cr_status cr_snapshot_update(
    cr_session *session,
    const char *path,
    const uint8_t *source,
    size_t source_len,
    const cr_options *options,
    cr_snapshot **output);

cr_status cr_snapshot_apply(
    cr_session *session,
    const cr_snapshot *snapshot,
    const cr_edit *edits,
    size_t edit_count,
    cr_snapshot **output);

cr_status cr_snapshot_query(
    cr_session *session,
    const cr_snapshot *snapshot,
    cr_query_kind kind,
    cr_result *output);

/* Releases one retained snapshot handle; NULL is ignored. */
void cr_snapshot_release(cr_snapshot *snapshot);

cr_status cr_jit_compile(
    cr_session *session,
    const char *path,
    const uint8_t *source,
    size_t source_len,
    const cr_options *options,
    cr_result *result,
    cr_jit **output);

/* Looked up addresses remain valid until the JIT is destroyed; missing names return NULL. */
void *cr_jit_lookup(cr_jit *jit, const char *name);

void cr_jit_destroy(cr_jit *jit);

void cr_session_destroy(cr_session *session);

/* Destroy a result before reusing its output struct. */
void cr_result_destroy(cr_result *result);

#ifdef __cplusplus
}
#endif

#endif
