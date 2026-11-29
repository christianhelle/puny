const std = @import("std");
const client = @import("client.zig");
const openai = @import("openai.zig");

pub const default_models_dir = "~/.cache/puny/models";

/// In-process llama.cpp inference. Stubbed until the llama build is wired up:
/// every network-free entry point reports `error.LlamaNotBuilt`.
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
        _ = self;
        return error.LlamaNotBuilt;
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
