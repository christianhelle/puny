// C++ side of the in-process llama.cpp provider. Every exported function
// catches all exceptions: nothing may unwind into Zig.

#include "shim.h"

#include "chat.h"
#include "common.h"
#include "llama.h"
#include "sampling.h"

#include <algorithm>
#include <cstring>
#include <exception>
#include <memory>
#include <string>
#include <vector>

struct pl_model {
    llama_model *model = nullptr;
    llama_context *ctx = nullptr;
    common_chat_templates_ptr tmpls;
    // Tokens currently in the KV cache, in order. Reused as a prefix next turn.
    std::vector<llama_token> cached;
    int n_ctx = 0;
};

namespace {

bool backend_ready = false;

void noop_log(enum ggml_log_level, const char *, void *) {}

void set_error(char *err, size_t err_len, const char *message) {
    if (err == nullptr || err_len == 0) return;
    std::strncpy(err, message, err_len - 1);
    err[err_len - 1] = '\0';
}

bool ends_with_any(const std::string &text, const std::vector<std::string> &stops) {
    for (const auto &stop : stops) {
        if (!stop.empty() && text.size() >= stop.size() &&
            text.compare(text.size() - stop.size(), stop.size(), stop) == 0) {
            return true;
        }
    }
    return false;
}

// Many chat templates accept a single system message, at the front. Puny can
// send several, so fold them into one, as LM Studio does.
std::vector<common_chat_msg> merge_system_messages(const std::vector<common_chat_msg> &msgs) {
    common_chat_msg system;
    system.role = "system";
    bool has_system = false;
    std::vector<common_chat_msg> out;
    for (const auto &msg : msgs) {
        if (msg.role != "system") {
            out.push_back(msg);
            continue;
        }
        if (has_system) system.content += "\n\n";
        system.content += msg.content;
        has_system = true;
    }
    if (has_system) out.insert(out.begin(), system);
    return out;
}

// Forwards one diff to the callback. Returns true when the callback asks to stop.
bool emit(pl_event_fn cb, void *ctx, const common_chat_msg_diff &diff) {
    if (!diff.reasoning_content_delta.empty() &&
        cb(ctx, PL_REASONING, 0, nullptr, 0, nullptr, 0,
           diff.reasoning_content_delta.data(), diff.reasoning_content_delta.size())) {
        return true;
    }
    if (!diff.content_delta.empty() &&
        cb(ctx, PL_CONTENT, 0, nullptr, 0, nullptr, 0, diff.content_delta.data(), diff.content_delta.size())) {
        return true;
    }
    if (diff.tool_call_index == std::string::npos) return false;

    const int index = static_cast<int>(diff.tool_call_index);
    const auto &call = diff.tool_call_delta;
    if (!call.name.empty()) {
        std::string id = call.id.empty() ? "call_" + std::to_string(index) : call.id;
        if (cb(ctx, PL_TOOL_START, index, id.data(), id.size(), call.name.data(), call.name.size(), nullptr, 0)) {
            return true;
        }
    }
    if (!call.arguments.empty() &&
        cb(ctx, PL_TOOL_DELTA, index, nullptr, 0, nullptr, 0, call.arguments.data(), call.arguments.size())) {
        return true;
    }
    return false;
}

struct stop_check {
    pl_stop_fn fn;
    void *ctx;
};

// llama.cpp keeps loading while this returns true.
bool keep_loading(float, void *user_data) {
    const auto *stop = static_cast<const stop_check *>(user_data);
    return stop->fn == nullptr || stop->fn(stop->ctx) == 0;
}

} // namespace

extern "C" pl_model *pl_load(const char *path, int n_ctx, int n_gpu_layers,
                             pl_stop_fn should_stop, void *stop_ctx, char *err, size_t err_len) {
    try {
        if (!backend_ready) {
            llama_log_set(noop_log, nullptr);
            llama_backend_init();
            backend_ready = true;
        }

        stop_check stop{should_stop, stop_ctx};
        llama_model_params mparams = llama_model_default_params();
        mparams.n_gpu_layers = n_gpu_layers;
        mparams.progress_callback = keep_loading;
        mparams.progress_callback_user_data = &stop;
        // Owned here until every step succeeds, so a throw cannot leak them.
        std::unique_ptr<llama_model, decltype(&llama_model_free)> model(
            llama_model_load_from_file(path, mparams), llama_model_free);
        if (!model) {
            set_error(err, err_len, keep_loading(0, &stop) ? "failed to load model" : "model load cancelled");
            return nullptr;
        }

        llama_context_params cparams = llama_context_default_params();
        cparams.n_ctx = static_cast<uint32_t>(n_ctx);
        cparams.n_batch = 512;
        std::unique_ptr<llama_context, decltype(&llama_free)> ctx(llama_init_from_model(model.get(), cparams), llama_free);
        if (!ctx) {
            set_error(err, err_len, "failed to create llama context");
            return nullptr;
        }

        auto m = std::make_unique<pl_model>();
        m->tmpls = common_chat_templates_init(model.get(), "");
        m->n_ctx = static_cast<int>(llama_n_ctx(ctx.get()));
        m->model = model.release();
        m->ctx = ctx.release();
        return m.release();
    } catch (const std::exception &e) {
        set_error(err, err_len, e.what());
        return nullptr;
    } catch (...) {
        set_error(err, err_len, "unknown error loading model");
        return nullptr;
    }
}

extern "C" void pl_free(pl_model *m) {
    if (m == nullptr) return;
    try {
        llama_free(m->ctx);
        llama_model_free(m->model);
        delete m;
    } catch (...) {
    }
}

extern "C" int pl_n_ctx(const pl_model *m) {
    return m == nullptr ? 0 : m->n_ctx;
}

extern "C" int pl_chat(pl_model *m, const char *request_json, size_t len, double temperature,
                       pl_event_fn cb, void *ctx, pl_usage *usage, char *err, size_t err_len) {
    try {
        if (m == nullptr) {
            set_error(err, err_len, "model is not loaded");
            return 1;
        }
        const llama_vocab *vocab = llama_model_get_vocab(m->model);
        const common_json request = common_json::parse(std::string(request_json, len));

        common_chat_templates_inputs inputs;
        inputs.messages = merge_system_messages(common_chat_msgs_parse_oaicompat(request.at("messages")));
        if (request.contains("tools") && request.at("tools").size() > 0) {
            inputs.tools = common_chat_tools_parse_oaicompat(request.at("tools"));
        }
        inputs.use_jinja = true;
        inputs.add_generation_prompt = true;
        inputs.parallel_tool_calls = true;
        inputs.reasoning_format = COMMON_REASONING_FORMAT_AUTO;

        common_chat_session session(m->tmpls.get(), vocab, inputs);
        const std::string prompt = session.prompt().str();
        const std::vector<llama_token> tokens = common_tokenize(vocab, prompt, /*add_special=*/true, /*parse_special=*/true);

        const int64_t n_ctx = m->n_ctx;
        if (static_cast<int64_t>(tokens.size()) > n_ctx) {
            set_error(err, err_len, ("prompt exceeds context window (" + std::to_string(tokens.size()) +
                                     " > n_ctx)").c_str());
            return 1;
        }

        // Prefix reuse: keep the KV cache up to the common prefix, decode the rest.
        size_t n_keep = 0;
        while (n_keep < m->cached.size() && n_keep < tokens.size() && m->cached[n_keep] == tokens[n_keep]) {
            n_keep++;
        }
        if (n_keep == tokens.size()) n_keep--; // at least one token must be decoded to get logits

        llama_memory_t mem = llama_get_memory(m->ctx);
        if (!llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(n_keep), -1)) {
            // Some memory types (recurrent models) cannot drop a suffix: start over.
            llama_memory_seq_rm(mem, 0, -1, -1);
            n_keep = 0;
        }
        m->cached.resize(n_keep);

        const size_t n_batch = 512;
        for (size_t i = n_keep; i < tokens.size(); i += n_batch) {
            // Prompt decoding emits nothing, so ask about cancellation here.
            if (cb(ctx, PL_POLL, 0, nullptr, 0, nullptr, 0, nullptr, 0) != 0) {
                if (usage != nullptr) {
                    usage->prompt_tokens = static_cast<int64_t>(tokens.size());
                    usage->cached_tokens = static_cast<int64_t>(n_keep);
                    usage->stopped_by_callback = 1;
                }
                return 0;
            }
            const size_t n = std::min(n_batch, tokens.size() - i);
            llama_batch batch = llama_batch_get_one(const_cast<llama_token *>(tokens.data() + i), static_cast<int>(n));
            if (llama_decode(m->ctx, batch) != 0) {
                m->cached.clear();
                llama_memory_seq_rm(mem, 0, -1, -1);
                set_error(err, err_len, "llama_decode failed while reading the prompt");
                return 1;
            }
            // Only decoded tokens count as cached, so a cancel keeps a valid prefix.
            m->cached.insert(m->cached.end(), tokens.begin() + static_cast<std::ptrdiff_t>(i),
                             tokens.begin() + static_cast<std::ptrdiff_t>(i + n));
        }

        common_params_sampling sampling;
        sampling.temp = temperature >= 0 ? static_cast<float>(temperature) : 0.7f;
        session.apply_sampling(sampling);
        common_sampler *smpl = common_sampler_init(m->model, sampling);

        int64_t output_tokens = 0;
        int stopped = 0;
        bool had_tool_calls = false;
        std::string generated;
        common_chat_msg prev = session.msg();
        try {
            while (static_cast<int64_t>(m->cached.size()) < n_ctx) {
                const llama_token tok = common_sampler_sample(smpl, m->ctx, -1);
                common_sampler_accept(smpl, tok, true);
                if (llama_vocab_is_eog(vocab, tok)) break;

                const std::string piece = common_token_to_piece(m->ctx, tok, /*special=*/true);
                generated += piece;
                session.feed(common_chat_input(piece));
                const common_chat_msg next = session.msg();
                bool stop = false;
                for (const auto &diff : common_chat_msg_diff::compute_diffs(prev, next)) {
                    if (emit(cb, ctx, diff)) {
                        stop = true;
                        break;
                    }
                }
                prev = next;
                if (stop) {
                    stopped = 1;
                    break;
                }
                if (ends_with_any(generated, session.additional_stops())) break;

                llama_batch batch = llama_batch_get_one(const_cast<llama_token *>(&tok), 1);
                if (llama_decode(m->ctx, batch) != 0) {
                    common_sampler_free(smpl);
                    set_error(err, err_len, "llama_decode failed while generating");
                    return 1;
                }
                m->cached.push_back(tok);
                output_tokens++;
            }

            const common_chat_msg done = session.finish();
            for (const auto &diff : common_chat_msg_diff::compute_diffs(prev, done)) {
                if (emit(cb, ctx, diff)) {
                    stopped = 1;
                    break;
                }
            }
            had_tool_calls = !done.tool_calls.empty();
        } catch (...) {
            common_sampler_free(smpl);
            throw;
        }
        common_sampler_free(smpl);

        if (usage != nullptr) {
            usage->prompt_tokens = static_cast<int64_t>(tokens.size());
            usage->cached_tokens = static_cast<int64_t>(n_keep);
            usage->output_tokens = output_tokens;
            usage->stopped_by_callback = stopped;
            usage->had_tool_calls = had_tool_calls ? 1 : 0;
        }
        return 0;
    } catch (const std::exception &e) {
        set_error(err, err_len, e.what());
        return 1;
    } catch (...) {
        set_error(err, err_len, "unknown error during generation");
        return 1;
    }
}
