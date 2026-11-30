const std = @import("std");
const build_options = @import("build_options");
const client = @import("client.zig");
const openai = @import("openai.zig");
const cancel = @import("../core/cancel.zig");
pub const models = @import("llama/models.zig");
const shim = if (build_options.llama) @import("llama/shim.zig") else @import("llama/shim_stub.zig");

pub const default_models_dir = "~/.cache/puny/models";

/// What to tell someone who picks llama.cpp in a build that does not link it.
pub const not_built_hint = "puny was built without llama.cpp support; rebuild with -Dllama=true";

/// Context window the model is loaded with, unless PUNY_LLAMA_CTX says otherwise.
pub const default_n_ctx: u32 = 16384;

/// Layers offloaded to the GPU. Harmless on a CPU-only build.
const n_gpu_layers: i32 = 999;

/// Event kinds the shim reports. Values match `pl_kind` in shim.h.
pub const EventKind = enum(c_int) {
    content = 0,
    reasoning = 1,
    tool_start = 2,
    tool_delta = 3,
    /// Asks whether to stop; carries no event.
    poll = 4,
    _,
};

/// Maps one shim event to the stream event puny's chat loop consumes. Unknown
/// kinds map to null and are dropped.
pub fn mapEvent(kind: EventKind, index: usize, id: []const u8, name: []const u8, text: []const u8) ?openai.StreamEvent {
    return switch (kind) {
        .content => .{ .content = text },
        .reasoning => .{ .reasoning = text },
        .tool_start => .{ .tool_call_start = .{ .index = index, .id = id, .name = name } },
        .tool_delta => .{ .tool_call_delta = .{ .index = index, .arguments = text } },
        .poll, _ => null,
    };
}

/// Environment values the llama build reads. The default build never reads
/// the environment, so this stays empty there.
fn processEnv() models.Env {
    if (!build_options.llama) return .{};
    return .{
        .home = getenv("HOME") orelse getenv("USERPROFILE"),
        .hf_hub_cache = getenv("HF_HUB_CACHE"),
        .hf_home = getenv("HF_HOME"),
        .ollama_models = getenv("OLLAMA_MODELS"),
        .ollama_system_dir = if (@import("builtin").os.tag == .linux) "/usr/share/ollama/.ollama/models" else null,
    };
}

fn getenv(name: [:0]const u8) ?[]const u8 {
    if (!build_options.llama) return null;
    const value = std.c.getenv(name.ptr) orelse return null;
    return std.mem.span(value);
}

fn contextSize() u32 {
    return parseContextSize(getenv("PUNY_LLAMA_CTX"));
}

/// A `PUNY_LLAMA_CTX` value, or the default when it is unset, not a number,
/// zero, or too large for llama.cpp's `int` context size.
fn parseContextSize(text: ?[]const u8) u32 {
    const value = text orelse return default_n_ctx;
    const size = std.fmt.parseInt(u32, value, 10) catch return default_n_ctx;
    if (size == 0 or size > std.math.maxInt(c_int)) return default_n_ctx;
    return size;
}

/// The one model this process has loaded. Native state is owned here, not by
/// the Client: `/new` and provider rebuilds make new Clients without `deinit`,
/// and reloading a multi-GB model each time would be far too slow.
var loaded: ?struct {
    model: *shim.Model,
    path: [:0]u8,
} = null;

fn ensureLoaded(path: []const u8) !*shim.Model {
    if (loaded) |current| {
        if (std.mem.eql(u8, current.path, path)) return current.model;
        shim.free(current.model);
        std.heap.page_allocator.free(current.path);
        loaded = null;
    }
    const path_z = try std.heap.page_allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    errdefer std.heap.page_allocator.free(path_z);
    const model = try shim.load(path_z, contextSize(), n_gpu_layers, stopRequested, null);
    loaded = .{ .model = model, .path = path_z };
    return model;
}

/// Tells the engine to abort a model load once the user cancels.
fn stopRequested(_: ?*anyopaque) callconv(.c) c_int {
    return @intFromBool(cancel.isCancelled());
}

/// Resolves a model id to its GGUF path, with every root found from the
/// environment. The result lives in `arena`.
fn resolveModelPath(arena: std.mem.Allocator, io: std.Io, models_dir: []const u8, id: []const u8) ![]u8 {
    const roots = try models.discoverRoots(arena, io, processEnv(), models_dir);
    return models.resolvePath(arena, io, roots, id);
}

/// Carries shim events into the caller's stream callback. Errors from the
/// callback are kept here, since they cannot cross the C boundary.
const Trampoline = struct {
    callback: openai.StreamCallback,
    err: ?anyerror = null,

    fn event(
        ctx: ?*anyopaque,
        kind: c_int,
        index: c_int,
        id: ?[*]const u8,
        id_len: usize,
        name: ?[*]const u8,
        name_len: usize,
        text: ?[*]const u8,
        text_len: usize,
    ) callconv(.c) c_int {
        const self: *Trampoline = @ptrCast(@alignCast(ctx.?));
        if (cancel.isCancelled()) return 1;
        const ev = mapEvent(
            @fromBackingInt(@intCast(kind)),
            @intCast(index),
            slice(id, id_len),
            slice(name, name_len),
            slice(text, text_len),
        ) orelse return 0;
        self.callback.emit(ev) catch |err| {
            self.err = err;
            return 1;
        };
        return 0;
    }

    fn slice(ptr: ?[*]const u8, len: usize) []const u8 {
        return if (ptr) |p| p[0..len] else "";
    }
};

/// In-process llama.cpp inference. Without `-Dllama=true` every call that
/// needs the engine reports `error.LlamaNotBuilt`.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    models_dir: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, models_dir: []const u8) Client {
        return .{ .allocator = allocator, .io = io, .models_dir = models_dir };
    }

    pub fn deinit(self: *Client) void {
        _ = self;
    }

    /// A new url is a new models dir; the other settings are for HTTP clients.
    pub fn setConfig(self: *Client, config: client.ClientConfig) void {
        if (config.base_url) |dir| self.models_dir = dir;
    }

    pub fn listModels(self: *Client) !client.Owned(client.ModelsList) {
        if (!build_options.llama) return error.LlamaNotBuilt;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const roots = try models.discoverRoots(arena.allocator(), self.io, processEnv(), self.models_dir);
        return models.listAll(self.allocator, self.io, roots);
    }

    /// The loaded model reports its window. Any other model has not been
    /// loaded yet, so ask again later.
    pub fn contextLength(self: *Client, model_key: []const u8) client.ContextLookup {
        if (!build_options.llama) return .not_loaded;
        const current = loaded orelse return .not_loaded;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = resolveModelPath(arena.allocator(), self.io, self.models_dir, model_key) catch return .not_loaded;
        if (!std.mem.eql(u8, current.path, path)) return .not_loaded;
        return .from(shim.nCtx(current.model));
    }

    pub fn chatStreaming(self: *Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
        if (!build_options.llama) return error.LlamaNotBuilt;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const path = try resolveModelPath(a, self.io, self.models_dir, request.model);
        if (cancel.isCancelled()) return error.Canceled;
        const model = ensureLoaded(path) catch |err| {
            if (cancel.isCancelled()) return error.Canceled;
            return err;
        };
        const payload = try openai.requestPayload(a, request);
        const temperature: f64 = request.temperature orelse -1;

        var trampoline = Trampoline{ .callback = callback };
        const usage = shim.chat(model, payload, temperature, Trampoline.event, &trampoline) catch |err| {
            if (trampoline.err) |callback_err| return callback_err;
            if (cancel.isCancelled()) return error.Canceled;
            return err;
        };
        if (trampoline.err) |callback_err| return callback_err;
        if (cancel.isCancelled()) return error.Canceled;

        try callback.emit(.{ .usage = .{
            .input_tokens = usage.prompt_tokens,
            .output_tokens = usage.output_tokens,
            .cached_input_tokens = usage.cached_tokens,
        } });
        try callback.emit(.{ .finish = if (usage.had_tool_calls != 0) "tool_calls" else "stop" });
    }
};

test "parseContextSize keeps sizes llama.cpp accepts and defaults the rest" {
    try std.testing.expectEqual(default_n_ctx, parseContextSize(null));
    try std.testing.expectEqual(@as(u32, 32768), parseContextSize("32768"));
    try std.testing.expectEqual(default_n_ctx, parseContextSize("0"));
    try std.testing.expectEqual(default_n_ctx, parseContextSize("2147483648"));
    try std.testing.expectEqual(default_n_ctx, parseContextSize("lots"));
}

test "mapEvent maps each shim kind to its stream event" {
    try std.testing.expectEqualStrings("hi", mapEvent(.content, 0, "", "", "hi").?.content);
    try std.testing.expectEqualStrings("think", mapEvent(.reasoning, 0, "", "", "think").?.reasoning);

    const start = mapEvent(.tool_start, 2, "call_9", "read_file", "").?.tool_call_start;
    try std.testing.expectEqual(@as(usize, 2), start.index);
    try std.testing.expectEqualStrings("call_9", start.id);
    try std.testing.expectEqualStrings("read_file", start.name);

    const delta = mapEvent(.tool_delta, 1, "", "", "{\"path\":").?.tool_call_delta;
    try std.testing.expectEqual(@as(usize, 1), delta.index);
    try std.testing.expectEqualStrings("{\"path\":", delta.arguments);
}

test "mapEvent drops kinds it does not know" {
    try std.testing.expect(mapEvent(@fromBackingInt(@intCast(99)), 0, "", "", "x") == null);
}

test "mapEvent drops cancellation polls" {
    try std.testing.expect(mapEvent(.poll, 0, "", "", "") == null);
}

test "setConfig switches the models dir and keeps it when no url is given" {
    var c = Client.init(std.testing.allocator, std.testing.io, "/old");
    defer c.deinit();
    c.setConfig(.{ .base_url = "/new" });
    try std.testing.expectEqualStrings("/new", c.models_dir);
    c.setConfig(.{});
    try std.testing.expectEqualStrings("/new", c.models_dir);
}

test "contextLength asks again later when no model is loaded" {
    var c = Client.init(std.testing.allocator, std.testing.io, default_models_dir);
    defer c.deinit();
    try std.testing.expectEqual(client.ContextLookup.not_loaded, c.contextLength("any-model"));
}

test "chatStreaming reports LlamaNotBuilt in the default build" {
    if (build_options.llama) return error.SkipZigTest;
    var c = Client.init(std.testing.allocator, std.testing.io, default_models_dir);
    defer c.deinit();
    const request = openai.ChatRequest{ .model = "local:x.gguf", .messages = &.{.{ .user = "hi" }}, .tools = &.{} };
    const Sink = struct {
        fn event(context: *anyopaque, ev: openai.StreamEvent) anyerror!void {
            _ = context;
            _ = ev;
        }
    };
    var dummy: u8 = 0;
    const callback = openai.StreamCallback{ .context = &dummy, .vtable = &.{ .event = Sink.event, .reset = null } };
    try std.testing.expectError(error.LlamaNotBuilt, c.chatStreaming(request, callback));
}

test "listModels reports LlamaNotBuilt in the default build" {
    if (build_options.llama) return error.SkipZigTest;
    var c = Client.init(std.testing.allocator, std.testing.io, default_models_dir);
    defer c.deinit();
    try std.testing.expectError(error.LlamaNotBuilt, c.listModels());
}
