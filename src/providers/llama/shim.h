/* C ABI between puny (Zig) and llama.cpp (C++). No C++ type crosses this line,
 * and no C++ exception escapes it. */
#ifndef PUNY_LLAMA_SHIM_H
#define PUNY_LLAMA_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct pl_model pl_model;

enum pl_kind {
    PL_CONTENT = 0,
    PL_REASONING = 1,
    PL_TOOL_START = 2,
    PL_TOOL_DELTA = 3,
};

/* Return non-zero to stop generation. */
typedef int (*pl_event_fn)(void *ctx, int kind, int index,
                           const char *id, size_t id_len,
                           const char *name, size_t name_len,
                           const char *text, size_t text_len);

typedef struct {
    int64_t prompt_tokens;
    int64_t cached_tokens;
    int64_t output_tokens;
    int stopped_by_callback;
    int had_tool_calls;
} pl_usage;

pl_model *pl_load(const char *path, int n_ctx, int n_gpu_layers, char *err, size_t err_len);
void pl_free(pl_model *m);
int pl_n_ctx(const pl_model *m);
/* Returns 0 on success, non-zero with `err` filled on failure. */
int pl_chat(pl_model *m, const char *request_json, size_t len, double temperature,
            pl_event_fn cb, void *ctx, pl_usage *usage, char *err, size_t err_len);

#ifdef __cplusplus
}
#endif

#endif
