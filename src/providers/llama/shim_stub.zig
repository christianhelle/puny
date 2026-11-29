//! Stand-in for shim.zig in the default build, where llama.cpp is not linked.
//! Same surface, every call reports that the build lacks llama.cpp.

const std = @import("std");

pub const Model = opaque {};

pub const Usage = extern struct {
    prompt_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    output_tokens: i64 = 0,
    stopped_by_callback: c_int = 0,
    had_tool_calls: c_int = 0,
};

pub const kind_content: c_int = 0;
pub const kind_reasoning: c_int = 1;
pub const kind_tool_start: c_int = 2;
pub const kind_tool_delta: c_int = 3;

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

pub fn load(path: [:0]const u8, n_ctx: u32, n_gpu_layers: i32, should_stop: ?StopFn, stop_ctx: ?*anyopaque) error{LlamaNotBuilt}!*Model {
    _ = path;
    _ = n_ctx;
    _ = n_gpu_layers;
    _ = should_stop;
    _ = stop_ctx;
    return error.LlamaNotBuilt;
}

pub fn free(model: *Model) void {
    _ = model;
}

pub fn nCtx(model: *const Model) u32 {
    _ = model;
    return 0;
}

pub fn chat(
    model: *Model,
    request_json: []const u8,
    temperature: f64,
    cb: EventFn,
    ctx: ?*anyopaque,
) error{LlamaNotBuilt}!Usage {
    _ = model;
    _ = request_json;
    _ = temperature;
    _ = cb;
    _ = ctx;
    return error.LlamaNotBuilt;
}
