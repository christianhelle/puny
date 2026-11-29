const std = @import("std");
const build_options = @import("build_options");
const client = @import("client.zig");
const openai = @import("openai.zig");
pub const models = @import("llama/models.zig");

pub const default_models_dir = "~/.cache/puny/models";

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

/// In-process llama.cpp inference. Inference is stubbed until the llama build
/// is wired up: without `-Dllama=true` every call reports `error.LlamaNotBuilt`.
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

    pub fn setConfig(self: *Client, config: client.ClientConfig) void {
        _ = self;
        _ = config;
    }

    pub fn listModels(self: *Client) !client.Owned(client.ModelsList) {
        if (!build_options.llama) return error.LlamaNotBuilt;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const roots = try models.discoverRoots(arena.allocator(), self.io, processEnv(), self.models_dir);
        return models.listAll(self.allocator, self.io, roots);
    }

    pub fn contextLength(self: *Client, model_key: []const u8) client.ContextLookup {
        _ = self;
        _ = model_key;
        return .not_loaded;
    }

    pub fn chatStreaming(self: *Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
        _ = self;
        _ = request;
        _ = callback;
        return error.LlamaNotBuilt;
    }
};

test "contextLength asks again later when no model is loaded" {
    var c = Client.init(std.testing.allocator, std.testing.io, default_models_dir);
    defer c.deinit();
    try std.testing.expectEqual(client.ContextLookup.not_loaded, c.contextLength("any-model"));
}

test "chatStreaming reports LlamaNotBuilt in the default build" {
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
