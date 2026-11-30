//! Zig side of the C ABI in shim.h. Only the llama build links this file.
//! Declarations are written by hand rather than through @cImport: the
//! surface is a handful of functions and the C++ side never leaks types.

const std = @import("std");

pub const Model = opaque {};

/// Mirrors `pl_usage`.
pub const Usage = extern struct {
    prompt_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    output_tokens: i64 = 0,
    stopped_by_callback: c_int = 0,
    had_tool_calls: c_int = 0,
};

/// Mirrors `pl_kind`.
pub const kind_content: c_int = 0;
pub const kind_reasoning: c_int = 1;
pub const kind_tool_start: c_int = 2;
pub const kind_tool_delta: c_int = 3;
pub const kind_poll: c_int = 4;

/// Mirrors `pl_event_fn`. Return non-zero to stop generation.
pub const EventFn = *const fn (
    ctx: ?*anyopaque,
    kind: c_int,
    index: c_int,
    id: ?[*]const u8,
    id_len: usize,
    name: ?[*]const u8,
    name_len: usize,
    text: ?[*]const u8,
    text_len: usize,
) callconv(.c) c_int;

/// Mirrors `pl_stop_fn`. Return non-zero to abort.
pub const StopFn = *const fn (ctx: ?*anyopaque) callconv(.c) c_int;

extern fn pl_load(
    path: [*:0]const u8,
    n_ctx: c_int,
    n_gpu_layers: c_int,
    should_stop: ?StopFn,
    stop_ctx: ?*anyopaque,
    err: [*]u8,
    err_len: usize,
) ?*Model;
extern fn pl_free(model: *Model) void;
extern fn pl_n_ctx(model: *const Model) c_int;
extern fn pl_chat(
    model: *Model,
    request_json: [*]const u8,
    len: usize,
    temperature: f64,
    cb: EventFn,
    ctx: ?*anyopaque,
    usage: *Usage,
    err: [*]u8,
    err_len: usize,
) c_int;

fn errorText(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

/// Loads a GGUF file. The model is owned by the caller until `free`. The load
/// stops early when `should_stop` returns non-zero.
pub fn load(path: [:0]const u8, n_ctx: u32, n_gpu_layers: i32, should_stop: ?StopFn, stop_ctx: ?*anyopaque) error{LlamaLoadFailed}!*Model {
    const ctx_size = std.math.cast(c_int, n_ctx) orelse {
        std.log.err("llama.cpp context size {d} is too large", .{n_ctx});
        return error.LlamaLoadFailed;
    };
    var err_buf: [512]u8 = @splat(0);
    return pl_load(path.ptr, ctx_size, n_gpu_layers, should_stop, stop_ctx, &err_buf, err_buf.len) orelse {
        std.log.err("llama.cpp could not load {s}: {s}", .{ path, errorText(&err_buf) });
        return error.LlamaLoadFailed;
    };
}

pub fn free(model: *Model) void {
    pl_free(model);
}

pub fn nCtx(model: *const Model) u32 {
    return @intCast(pl_n_ctx(model));
}

/// Runs one chat turn. `request_json` is an OpenAI chat completion request.
/// Events go to `cb` as they are generated.
pub fn chat(
    model: *Model,
    request_json: []const u8,
    temperature: f64,
    cb: EventFn,
    ctx: ?*anyopaque,
) error{LlamaChatFailed}!Usage {
    var usage: Usage = .{};
    var err_buf: [512]u8 = @splat(0);
    const status = pl_chat(model, request_json.ptr, request_json.len, temperature, cb, ctx, &usage, &err_buf, err_buf.len);
    if (status != 0) {
        std.log.err("llama.cpp chat failed: {s}", .{errorText(&err_buf)});
        return error.LlamaChatFailed;
    }
    return usage;
}
