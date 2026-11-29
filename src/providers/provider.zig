const std = @import("std");
const client = @import("client.zig");
const openai = @import("openai.zig");
const message = @import("message.zig");
const mock = @import("mock.zig");
const opencode_zen = @import("opencode_zen.zig");
const anthropic = @import("anthropic.zig");
const google = @import("google.zig");
const opencode_go = @import("opencode_go.zig");
const copilot = @import("copilot.zig");
const unsloth = @import("unsloth.zig");
const lmstudio_shim = @import("lmstudio_shim.zig");
const openai_shim = @import("openai_shim.zig");
const responses = @import("responses.zig");
const ollama = @import("ollama.zig");
const ollama_cloud = @import("ollama_cloud.zig");
const llama = @import("llama.zig");
const models_dev = @import("models_dev.zig");
const pricing = @import("pricing.zig");
const cancel = @import("../core/cancel.zig");

pub const ModelProvider = enum {
    lmstudio,
    opencode_zen,
    opencode_go,
    copilot,
    unsloth,
    ollama,
    ollama_cloud,
    llama,
    mock,
};

pub fn parseModelProvider(name: []const u8) ?ModelProvider {
    if (std.mem.eql(u8, name, "opencode")) return .opencode_zen;
    if (std.mem.eql(u8, name, "opencode-go")) return .opencode_go;
    const parsed = std.meta.stringToEnum(ModelProvider, name) orelse return null;
    return if (parsed == .mock) null else parsed;
}

pub const ClientConfig = client.ClientConfig;

pub fn getProviderDisplayName(selected_provider: ModelProvider) []const u8 {
    return switch (selected_provider) {
        .lmstudio => "LM Studio",
        .opencode_zen => "OpenCode Zen",
        .opencode_go => "OpenCode Go",
        .copilot => "GitHub Copilot",
        .unsloth => "Unsloth",
        .ollama => "Ollama",
        .ollama_cloud => "Ollama Cloud",
        .llama => "llama.cpp",
        .mock => "Mock",
    };
}

pub const ContextLookup = client.ContextLookup;
pub const ContextTier = client.ContextTier;

pub const Provider = union(enum) {
    lmstudio: client.Client,
    opencode: client.Client,
    opencode_go: client.Client,
    copilot: copilot.Client,
    unsloth: unsloth.Client,
    ollama: client.Client,
    ollama_cloud: client.Client,
    llama: llama.Client,
    mock: mock.MockClient,

    pub fn deinit(self: *Provider) void {
        switch (self.*) {
            inline else => |*p| p.deinit(),
        }
    }

    pub fn listModels(self: *Provider) !client.Owned(client.ModelsList) {
        const http_client_ptr: ?*client.Client = switch (self.*) {
            .lmstudio => |*c| c,
            .opencode, .opencode_go, .ollama, .ollama_cloud => |*c| c,
            .copilot => |*c| &c.inner,
            .unsloth => |*c| &c.inner,
            .mock, .llama => null,
        };
        const c = http_client_ptr orelse return self.listModelsInner();

        c.clearLastHttpFailure();
        var capture = client.HttpFailureCapture.init(c);
        defer capture.deinit();

        const original_observer = c.http_observer;
        c.http_observer = capture.observer();
        defer c.http_observer = original_observer;

        const result = self.listModelsInner() catch |err| {
            try capture.commit(c);
            return err;
        };
        try capture.commit(c);
        return result;
    }

    /// The context window `model_key` accepts, if the provider reports one.
    /// `tier` matters only for models priced in context tiers.
    pub fn contextLength(self: *Provider, model_key: []const u8, tier: ContextTier) ContextLookup {
        switch (self.*) {
            .ollama => |*c| return ollama.psContextLength(c, model_key),
            .ollama_cloud => |*c| return .from(ollama_cloud.showContextLength(c, model_key)),
            .llama => |*c| return c.contextLength(model_key),
            .opencode, .opencode_go => |*c| return .from(models_dev.fetchContextLength(
                c.allocator,
                c.io,
                models_dev.catalog_url,
                catalogProviderId(std.meta.activeTag(self.*)).?,
                model_key,
            )),
            else => {},
        }
        // A failed request (server not up yet, network hiccup) is not an
        // answer: report `.not_loaded` so the next request asks again
        // instead of leaving auto compaction off for the whole session.
        var models = self.listModels() catch return .not_loaded;
        defer models.deinit();
        return windowInList(models.value().models, model_key, tier);
    }

    /// The prices OpenCode Zen lists for `model_key`, or null when the
    /// provider does not bill in USD (the rest are subscriptions or flat
    /// plans) or the model lists no prices. An error means the list could not
    /// be read, so the caller may retry. Prices are allocated from
    /// `allocator`, which should outlive the session.
    pub fn modelPricing(self: *Provider, allocator: std.mem.Allocator, model_key: []const u8) !?pricing.ModelPricing {
        return switch (self.*) {
            .opencode => |*c| opencode_zen.fetchPricing(c, allocator, model_key),
            else => null,
        };
    }

    fn listModelsInner(self: *Provider) !client.Owned(client.ModelsList) {
        return switch (self.*) {
            .lmstudio => |*c| blk: {
                var owned = try lmstudio_shim.listModels(c);
                break :blk try lmstudio_shim.toSharedModels(&owned);
            },
            .opencode, .opencode_go, .ollama, .ollama_cloud => |*c| blk: {
                var owned = try openai_shim.listModels(c);
                break :blk try openai_shim.toSharedModels(&owned);
            },
            .unsloth => |*c| blk: {
                var owned = try openai_shim.listModels(&c.inner);
                break :blk try openai_shim.toSharedModels(&owned);
            },
            .copilot => |*c| blk: {
                var owned = try copilot.listModels(c);
                break :blk try copilot.toSharedModels(&owned);
            },
            .llama => |*c| c.listModels(),
            .mock => |*c| blk: {
                var owned = try c.listModels();
                break :blk try mock.MockClient.toSharedModels(&owned);
            },
        };
    }

    pub fn chatStreaming(self: *Provider, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
        return switch (self.*) {
            .lmstudio => |*c| chatStreamingCaptured(c, request, callback, chatStreamingLmStudio),
            .opencode => |*c| if (opencode_zen.isResponsesModel(request.model))
                chatStreamingCaptured(c, request, callback, chatStreamingResponses)
            else if (opencode_zen.isAnthropicModel(request.model))
                chatStreamingCaptured(c, request, callback, anthropic.chatStreaming)
            else if (google.isGoogleModel(request.model))
                chatStreamingCaptured(c, request, callback, google.chatStreamingGoogle)
            else
                chatStreamingCaptured(c, request, callback, chatStreamingOpenAi),
            .opencode_go => |*c| if (opencode_go.isResponsesModel(request.model))
                chatStreamingCaptured(c, request, callback, chatStreamingResponses)
            else if (opencode_go.isAnthropicModel(request.model))
                chatStreamingCaptured(c, request, callback, anthropic.chatStreaming)
            else
                chatStreamingCaptured(c, request, callback, chatStreamingOpenAi),
            .copilot => |*c| chatStreamingCopilotCaptured(c, request, callback),
            .unsloth => |*c| chatStreamingUnslothCaptured(c, request, callback),
            .ollama, .ollama_cloud => |*c| chatStreamingCaptured(c, request, callback, chatStreamingOpenAi),
            .mock => |*c| c.chatStreaming(request, callback),
            .llama => |*c| c.chatStreaming(request, callback),
        };
    }

    pub fn lastHttpFailure(self: *const Provider) ?*const client.HttpFailure {
        return switch (self.*) {
            .lmstudio => |*c| c.lastHttpFailure(),
            .opencode => |*c| c.lastHttpFailure(),
            .opencode_go => |*c| c.lastHttpFailure(),
            .copilot => |*c| c.inner.lastHttpFailure(),
            .unsloth => |*c| c.inner.lastHttpFailure(),
            .ollama, .ollama_cloud => |*c| c.lastHttpFailure(),
            .mock, .llama => null,
        };
    }

    /// Access the underlying Copilot client, when this provider is Copilot.
    pub fn asCopilot(self: *Provider) ?*copilot.Client {
        return switch (self.*) {
            .copilot => |*c| c,
            else => null,
        };
    }

    pub fn setConfig(self: *Provider, config: ClientConfig) void {
        switch (self.*) {
            .lmstudio, .opencode, .opencode_go, .ollama, .ollama_cloud => |*c| c.setConfig(config),
            .copilot => |*c| c.setConfig(config),
            .unsloth => |*c| c.setConfig(config),
            .mock => |*c| c.setConfig(config),
            .llama => |*c| c.setConfig(config),
        }
    }
};

/// The window `model_key` has in a provider's model list. The long-context
/// tier applies only to models that list one; others keep their one window.
pub fn windowInList(models: []const client.Model, model_key: []const u8, tier: ContextTier) ContextLookup {
    for (models) |model| {
        if (!std.mem.eql(u8, model.id, model_key)) continue;
        const long = tier == .long_context and model.long_context_length > 0;
        const length = if (long) model.long_context_length else model.context_length;
        const window = if (long) model.long_context_window else model.context_window;
        if (length <= 0) return .unreported;
        const prompt = std.math.cast(usize, length) orelse return .unreported;
        const shown: ?usize = if (window > 0) std.math.cast(usize, window) else null;
        return .{ .size = .{ .prompt = prompt, .window = shown } };
    }
    return .unreported;
}

/// The id models.dev files a provider under, for providers whose own model
/// list carries no context windows.
pub fn catalogProviderId(kind: std.meta.Tag(Provider)) ?[]const u8 {
    return switch (kind) {
        .opencode => "opencode",
        .opencode_go => "opencode-go",
        else => null,
    };
}

fn chatStreamingCaptured(
    c: *client.Client,
    request: openai.ChatRequest,
    callback: openai.StreamCallback,
    comptime stream: fn (*client.Client, openai.ChatRequest, openai.StreamCallback) anyerror!void,
) !void {
    c.clearLastHttpFailure();
    var capture = client.HttpFailureCapture.init(c);
    defer capture.deinit();

    const original_observer = c.http_observer;
    c.http_observer = capture.observer();
    defer c.http_observer = original_observer;

    stream(c, request, callback) catch |err| {
        try capture.commit(c);
        return err;
    };
    try capture.commit(c);
}

fn chatStreamingCopilotCaptured(c: *copilot.Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
    c.inner.clearLastHttpFailure();
    var capture = client.HttpFailureCapture.init(&c.inner);
    defer capture.deinit();

    const original_observer = c.inner.http_observer;
    c.inner.http_observer = capture.observer();
    defer c.inner.http_observer = original_observer;

    copilot.chatStreaming(c, request, callback) catch |err| {
        try capture.commit(&c.inner);
        return err;
    };
    try capture.commit(&c.inner);
}

fn chatStreamingUnslothCaptured(c: *unsloth.Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
    c.inner.clearLastHttpFailure();
    var capture = client.HttpFailureCapture.init(&c.inner);
    defer capture.deinit();

    const original_observer = c.inner.http_observer;
    c.inner.http_observer = capture.observer();
    defer c.inner.http_observer = original_observer;

    unsloth.chatStreaming(c, request, callback) catch |err| {
        try capture.commit(&c.inner);
        return err;
    };
    try capture.commit(&c.inner);
}

/// Streams through the hand-written OpenAI-compatible transport. This
/// intentionally routes LM Studio, Ollama, OpenCode Zen/Go via the OpenAI-compatible
/// `/v1/chat/completions` endpoint.
fn chatStreamingOpenAi(c: *client.Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
    return openai.chatStreaming(c, request, callback);
}

/// LM Studio renders the model's own chat template, and some (Qwen) reject any
/// system message that is not the first message of the conversation.
fn chatStreamingLmStudio(c: *client.Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
    var arena = std.heap.ArenaAllocator.init(c.allocator);
    defer arena.deinit();
    var merged_request = request;
    merged_request.messages = try message.mergeSystemMessages(arena.allocator(), request.messages);
    return openai.chatStreaming(c, merged_request, callback);
}

fn chatStreamingResponses(c: *client.Client, request: openai.ChatRequest, callback: openai.StreamCallback) !void {
    return responses.chatStreamingResponses(c, request, callback);
}

test "getProviderDisplayName maps known providers" {
    try std.testing.expectEqualStrings("LM Studio", getProviderDisplayName(.lmstudio));
    try std.testing.expectEqualStrings("OpenCode Zen", getProviderDisplayName(.opencode_zen));
    try std.testing.expectEqualStrings("OpenCode Go", getProviderDisplayName(.opencode_go));
    try std.testing.expectEqualStrings("GitHub Copilot", getProviderDisplayName(.copilot));
    try std.testing.expectEqualStrings("Unsloth", getProviderDisplayName(.unsloth));
    try std.testing.expectEqualStrings("Ollama", getProviderDisplayName(.ollama));
    try std.testing.expectEqualStrings("Ollama Cloud", getProviderDisplayName(.ollama_cloud));
    try std.testing.expectEqualStrings("llama.cpp", getProviderDisplayName(.llama));
    try std.testing.expectEqualStrings("Mock", getProviderDisplayName(.mock));
}

test "parseModelProvider accepts canonical names and legacy aliases" {
    try std.testing.expectEqual(.lmstudio, parseModelProvider("lmstudio").?);
    try std.testing.expectEqual(.opencode_zen, parseModelProvider("opencode_zen").?);
    try std.testing.expectEqual(.opencode_zen, parseModelProvider("opencode").?);
    try std.testing.expectEqual(.opencode_go, parseModelProvider("opencode_go").?);
    try std.testing.expectEqual(.opencode_go, parseModelProvider("opencode-go").?);
    try std.testing.expectEqual(.copilot, parseModelProvider("copilot").?);
    try std.testing.expectEqual(.unsloth, parseModelProvider("unsloth").?);
    try std.testing.expectEqual(.ollama, parseModelProvider("ollama").?);
    try std.testing.expectEqual(.ollama_cloud, parseModelProvider("ollama_cloud").?);
    try std.testing.expectEqual(.llama, parseModelProvider("llama").?);
    try std.testing.expect(parseModelProvider("mock") == null);
    try std.testing.expect(parseModelProvider("unknown") == null);
}

test "asCopilot returns null for non-copilot providers" {
    var mock_provider = Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer mock_provider.deinit();
    try std.testing.expect(mock_provider.asCopilot() == null);
}

test "asCopilot returns the copilot client" {
    var prov = Provider{ .copilot = copilot.Client.init(std.testing.allocator, std.testing.io, "gho_test_token") };
    defer prov.deinit();

    const as_copilot = prov.asCopilot();
    try std.testing.expect(as_copilot != null);
    try std.testing.expectEqualStrings("gho_test_token", as_copilot.?.github_token);
}

test "Provider.listModels dispatches to the mock provider" {
    var prov = Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    var owned = try prov.listModels();
    defer owned.deinit();
    const model_list = owned.value().models;
    try std.testing.expectEqual(@as(usize, 4), model_list.len);
    try std.testing.expectEqualStrings("mock-model", model_list[0].id);
    try std.testing.expectEqualStrings("mock-model-fast", model_list[1].id);
    try std.testing.expectEqualStrings("mock", model_list[0].provider);
    try std.testing.expectEqual(@as(i64, 128000), model_list[0].context_length);
}

test "Provider.contextLength asks Ollama Cloud's show endpoint for the model's window" {
    const server = try startProviderTestServer(.ok,
        \\{"model_info":{"deepseek_v41.context_length":1048576,"general.architecture":"deepseek_v41"}}
    );
    defer stopProviderTestServer(server);
    const url = try providerTestUrl(server);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama_cloud = client.Client.init(std.testing.allocator, std.testing.io, "key") };
    defer prov.deinit();
    prov.ollama_cloud.withBaseUrl(url);

    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 1048576 } }, prov.contextLength("deepseek-v4.1-flash", .default));
    try std.testing.expectEqualStrings("/api/show", server.getRequestPath());
}

test "Provider.contextLength asks local Ollama for the context a loaded model runs with" {
    const server = try startProviderTestServer(.ok,
        \\{"models":[{"name":"qwen3:8b","model":"qwen3:8b","context_length":32768}]}
    );
    defer stopProviderTestServer(server);
    const url = try providerTestUrl(server);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.ollama.withBaseUrl(url);

    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 32768 } }, prov.contextLength("qwen3:8b", .default));
    try std.testing.expectEqualStrings("/api/ps", server.getRequestPath());
}

test "Provider.contextLength says a model local Ollama has not loaded is not loaded yet" {
    const server = try startProviderTestServer(.ok, "{\"models\":[]}");
    defer stopProviderTestServer(server);
    const url = try providerTestUrl(server);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.ollama.withBaseUrl(url);

    try std.testing.expectEqual(ContextLookup.not_loaded, prov.contextLength("qwen3:8b", .default));
}

test "catalogProviderId names OpenCode's providers as models.dev does" {
    try std.testing.expectEqualStrings("opencode", catalogProviderId(.opencode).?);
    try std.testing.expectEqualStrings("opencode-go", catalogProviderId(.opencode_go).?);
    try std.testing.expectEqual(@as(?[]const u8, null), catalogProviderId(.copilot));
    try std.testing.expectEqual(@as(?[]const u8, null), catalogProviderId(.ollama));
}

test "windowInList picks the long-context limit only when that tier is chosen" {
    const models = [_]client.Model{
        .{ .id = "tiered", .display_name = "", .provider = "p", .context_length = 272000, .long_context_length = 872000, .context_window = 400000, .long_context_window = 1000000 },
        .{ .id = "single", .display_name = "", .provider = "p", .context_length = 128000 },
        .{ .id = "unreported", .display_name = "", .provider = "p", .context_length = 0 },
    };
    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 272000, .window = 400000 } }, windowInList(&models, "tiered", .default));
    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 872000, .window = 1000000 } }, windowInList(&models, "tiered", .long_context));
    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 128000 } }, windowInList(&models, "single", .long_context));
    try std.testing.expectEqual(ContextLookup.unreported, windowInList(&models, "unreported", .default));
    try std.testing.expectEqual(ContextLookup.unreported, windowInList(&models, "missing", .default));
}

test "Provider.contextLength finds the window in the model list" {
    var prov = Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    try std.testing.expectEqual(ContextLookup{ .size = .{ .prompt = 32000 } }, prov.contextLength("mock-model-fast", .default));
    try std.testing.expectEqual(ContextLookup.unreported, prov.contextLength("missing", .default));
}

test "Provider.contextLength asks again later when the model list cannot be fetched" {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    server.deinit(std.testing.io);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    try std.testing.expectEqual(ContextLookup.not_loaded, prov.contextLength("qwen2.5-7b", .default));
}

test "Provider.setConfig applies config to the copilot client" {
    var prov = Provider{ .copilot = copilot.Client.init(std.testing.allocator, std.testing.io, "old-token") };
    defer prov.deinit();

    prov.setConfig(.{ .base_url = "https://test.example.com", .api_key = "new-token" });

    const c = prov.asCopilot().?;
    try std.testing.expectEqualStrings("new-token", c.github_token);
    try std.testing.expectEqualStrings("https://test.example.com", c.inner.base_url);
}

test "Provider.setConfig applies config to the mock client" {
    var prov = Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    prov.setConfig(.{ .base_url = "https://ignored.example.com", .api_key = "ignored" });
}

test "Provider.setConfig applies config to the lmstudio client" {
    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();

    prov.setConfig(.{ .base_url = "http://localhost:1234", .api_key = "lm-key" });

    switch (prov) {
        .lmstudio => |c| {
            try std.testing.expectEqualStrings("http://localhost:1234", c.base_url);
            try std.testing.expectEqualStrings("lm-key", c.api_key);
        },
        else => unreachable,
    }
}

const TestRecorder = struct {
    events: std.ArrayList(openai.StreamEvent),
    allocator: std.mem.Allocator,

    fn callback(self: *TestRecorder) openai.StreamCallback {
        return .{
            .context = self,
            .vtable = &.{
                .event = event,
                .reset = null,
            },
        };
    }

    fn event(context: *anyopaque, ev: openai.StreamEvent) anyerror!void {
        const self: *TestRecorder = @ptrCast(@alignCast(context));
        const a = self.allocator;
        const owned: openai.StreamEvent = switch (ev) {
            .content => |content| .{ .content = try a.dupe(u8, content) },
            .reasoning => |reasoning| .{ .reasoning = try a.dupe(u8, reasoning) },
            .tool_call_start => |tc| .{ .tool_call_start = .{
                .index = tc.index,
                .id = try a.dupe(u8, tc.id),
                .name = try a.dupe(u8, tc.name),
            } },
            .tool_call_delta => |tc| .{ .tool_call_delta = .{
                .index = tc.index,
                .arguments = try a.dupe(u8, tc.arguments),
            } },
            .finish => |reason| .{ .finish = if (reason) |r| try a.dupe(u8, r) else null },
            .usage => |usage| .{ .usage = usage },
        };
        try self.events.append(self.allocator, owned);
    }
};

test "Provider.chatStreaming dispatches to the mock provider" {
    var prov = Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();
    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "mock-model",
        .messages = &.{.{ .user = "echo dispatch" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expect(rec.events.items.len > 0);
    var found_finish = false;
    for (rec.events.items) |ev| {
        switch (ev) {
            .finish => |finish| {
                try std.testing.expectEqualStrings("stop", finish.?);
                found_finish = true;
            },
            else => {},
        }
    }
    try std.testing.expect(found_finish);
}

const ProviderTestServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    status: std.http.Status,
    body: []const u8,
    request_path: std.ArrayList(u8) = .empty,
    request_body: std.ArrayList(u8) = .empty,
    request_path_mutex: std.atomic.Mutex = .unlocked,
    thread: std.Thread = undefined,
    session_header: [64]u8 = undefined,
    session_header_len: usize = 0,

    fn lockMutex(m: *std.atomic.Mutex) void {
        while (!m.tryLock()) {
            std.Thread.yield() catch {};
        }
    }

    fn serve(self: *@This()) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        {
            lockMutex(&self.request_path_mutex);
            defer self.request_path_mutex.unlock();
            self.request_path.appendSlice(std.testing.allocator, request.head.target) catch {};
            var it = request.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, client.session_header_name)) {
                    const len = @min(header.value.len, self.session_header.len);
                    @memcpy(self.session_header[0..len], header.value[0..len]);
                    self.session_header_len = len;
                }
            }
            var body_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buf);
            body_reader.appendRemaining(std.testing.allocator, &self.request_body, .limited(1 << 16)) catch {};
        }
        request.respond(self.body, .{ .status = self.status }) catch return;
    }

    fn getRequestBody(self: *@This()) []const u8 {
        lockMutex(&self.request_path_mutex);
        defer self.request_path_mutex.unlock();
        return self.request_body.items;
    }

    fn getSessionHeader(self: *@This()) []const u8 {
        lockMutex(&self.request_path_mutex);
        defer self.request_path_mutex.unlock();
        return self.session_header[0..self.session_header_len];
    }

    fn getRequestPath(self: *@This()) []const u8 {
        lockMutex(&self.request_path_mutex);
        defer self.request_path_mutex.unlock();
        return self.request_path.items;
    }
};

fn startProviderTestServer(status: std.http.Status, body: []const u8) !*ProviderTestServer {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    const server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const ctx = try std.testing.allocator.create(ProviderTestServer);
    errdefer std.testing.allocator.destroy(ctx);
    ctx.* = .{ .io = std.testing.io, .server = server, .status = status, .body = body };
    errdefer ctx.server.deinit(std.testing.io);
    ctx.thread = try std.Thread.spawn(.{}, ProviderTestServer.serve, .{ctx});
    return ctx;
}

fn stopProviderTestServer(ctx: *ProviderTestServer) void {
    ctx.server.deinit(std.testing.io);
    ctx.thread.join();
    ctx.request_path.deinit(std.testing.allocator);
    ctx.request_body.deinit(std.testing.allocator);
    std.testing.allocator.destroy(ctx);
}

fn providerTestUrl(ctx: *ProviderTestServer) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{ctx.server.socket.address.getPort()});
}

fn expectModelIds(owned: *client.Owned(client.ModelsList), expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, owned.value().models.len);
    for (expected, 0..) |id, i| {
        try std.testing.expectEqualStrings(id, owned.value().models[i].id);
    }
}

test "Provider.listModels dispatches to the lmstudio provider" {
    const body =
        \\{"models":[{"type":"llm","publisher":"lmstudio","key":"qwen2.5-7b","display_name":"Qwen2.5 7B","size_bytes":1,"max_context_length":32768,"loaded_instances":[],"format":"gguf"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try std.testing.expectEqualStrings("/api/v1/models", ctx.getRequestPath());
    try expectModelIds(&owned, &.{"qwen2.5-7b"});
}

test "Provider.listModels dispatches to the opencode provider" {
    const body =
        \\{"data":[{"id":"deepseek-v4-pro","object":"model","owned_by":"opencode"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try std.testing.expectEqualStrings("/v1/models", ctx.getRequestPath());
    try expectModelIds(&owned, &.{"deepseek-v4-pro"});
}

test "Provider.modelPricing reads OpenCode Zen prices for the model" {
    const body =
        \\{"data":[{"id":"deepseek-v4-pro","cost":{"text":{
        \\  "input":{"price":1.74,"cache":{"read":0.145}},
        \\  "output":{"price":3.48}}}}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = (try prov.modelPricing(arena, "deepseek-v4-pro")).?;

    try std.testing.expectEqual(@as(i64, 1_740_000_000), found.base.input);
    try std.testing.expectEqual(@as(i64, 3_480_000_000), found.base.output);
    try std.testing.expectEqualStrings("/v1/models", ctx.getRequestPath());
}

test "Provider.modelPricing says nothing for providers that do not bill in USD" {
    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = "http://127.0.0.1:1" });

    try std.testing.expect((try prov.modelPricing(std.testing.allocator, "deepseek-v4-pro")) == null);
}

test "Provider.listModels records the HTTP status on a server error" {
    const ctx = try startProviderTestServer(.service_unavailable, "overloaded");
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    try std.testing.expectError(error.ResponseError, prov.listModels());
    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.service_unavailable, failure.status);
    try std.testing.expectEqualStrings("overloaded", failure.body);
}

test "Provider.listModels clears a stale HTTP failure" {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    server.deinit(std.testing.io);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    switch (prov) {
        .opencode => |*c| c.last_http_failure = .{
            .status = .service_unavailable,
            .body = try std.testing.allocator.dupe(u8, "stale"),
        },
        else => unreachable,
    }

    if (prov.listModels()) |_| {
        return error.ExpectedConnectionFailure;
    } else |_| {}

    try std.testing.expect(prov.lastHttpFailure() == null);
}

test "Provider.listModels dispatches to the opencode-go provider" {
    const body =
        \\{"data":[{"id":"minimax-m3","object":"model","owned_by":"opencode"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try expectModelIds(&owned, &.{"minimax-m3"});
}

test "Provider.listModels dispatches to the unsloth provider" {
    const body =
        \\{"object":"list","data":[{"id":"unsloth/Qwen3-8B-GGUF","object":"model","created":0,"owned_by":"unsloth"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .unsloth = unsloth.Client.init(std.testing.allocator, std.testing.io, "sk-unsloth-test") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try std.testing.expectEqualStrings("/v1/models", ctx.getRequestPath());
    try expectModelIds(&owned, &.{"unsloth/Qwen3-8B-GGUF"});
}

test "Provider.listModels dispatches to the ollama provider" {
    const body =
        \\{"object":"list","data":[{"id":"qwen3:8b","object":"model","created":1757000000,"owned_by":"library"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try std.testing.expectEqualStrings("/v1/models", ctx.getRequestPath());
    try expectModelIds(&owned, &.{"qwen3:8b"});
}

test "Provider.chatStreaming dispatches to the ollama provider" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi from Ollama\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen3:8b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hi from Ollama", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming preserves ollama HTTP error details" {
    const body = "{\"error\":{\"message\":\"model \\\"missing\\\" not found, try pulling it first\"}}";
    const ctx = try startProviderTestServer(.not_found, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "missing",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.not_found, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
}

test "Provider.listModels dispatches to the ollama_cloud provider" {
    const body =
        \\{"object":"list","data":[{"id":"gpt-oss:120b","object":"model","created":1757000000,"owned_by":"ollama"}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama_cloud = client.Client.init(std.testing.allocator, std.testing.io, "ollama-cloud-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var owned = try prov.listModels();
    defer owned.deinit();
    try std.testing.expectEqualStrings("/v1/models", ctx.getRequestPath());
    try expectModelIds(&owned, &.{"gpt-oss:120b"});
}

test "Provider.chatStreaming dispatches to the ollama_cloud provider" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi from Ollama Cloud\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama_cloud = client.Client.init(std.testing.allocator, std.testing.io, "ollama-cloud-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "gpt-oss:120b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hi from Ollama Cloud", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming preserves ollama_cloud HTTP error details" {
    const body = "{\"error\":{\"message\":\"unauthorized\"}}";
    const ctx = try startProviderTestServer(.unauthorized, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .ollama_cloud = client.Client.init(std.testing.allocator, std.testing.io, "wrong-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "gpt-oss:120b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.unauthorized, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
}

test "Provider.chatStreaming loads the unsloth model and reports a late load failure" {
    const body = "  \n{\"_deferred_error\":{\"status_code\":507,\"detail\":\"Not enough GPU memory\"}}";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .unsloth = unsloth.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "unsloth/Qwen3-8B-GGUF",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    try std.testing.expectEqualStrings("/api/inference/load", ctx.getRequestPath());
    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(@as(u10, 507), @backingInt(failure.status));
    try std.testing.expect(std.mem.indexOf(u8, failure.body, "Not enough GPU memory") != null);
}

test "Provider.chatStreaming preserves unsloth HTTP error details" {
    const body = "{\"error\":{\"message\":\"Invalid API key\"}}";
    const ctx = try startProviderTestServer(.unauthorized, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .unsloth = unsloth.Client.init(std.testing.allocator, std.testing.io, "sk-unsloth-wrong") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "unsloth/Qwen3-8B-GGUF",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.unauthorized, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
}

test "Provider.listModels dispatches to the copilot provider" {
    const body =
        \\{"data":[{"id":"claude-sonnet-4.5","name":"Claude Sonnet 4.5","vendor":"Anthropic","model_picker_enabled":true,"capabilities":{"type":"chat"}}]}
    ;
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .copilot = copilot.Client.init(std.testing.allocator, std.testing.io, "gho_test") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    const token = try std.testing.allocator.dupe(u8, "tid=test");
    prov.copilot.copilot_token = token;
    prov.copilot.copilot_token_expires_at = std.Io.Timestamp.now(std.testing.io, .real).toSeconds() + 3600;

    var owned = try prov.listModels();
    defer owned.deinit();
    try expectModelIds(&owned, &.{"claude-sonnet-4.5"});
}

test "Provider.chatStreaming dispatches to the lmstudio provider" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi from LM\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen2.5-7b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hi from LM", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming sends LM Studio a single leading system message" {
    const body = "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen3.5-0.8b",
        .messages = &.{
            .{ .system = "You are Puny." },
            .{ .system = "<available_skills></available_skills>" },
            .{ .user = "say hi" },
        },
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, ctx.getRequestBody(), .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqualStrings("system", messages[0].object.get("role").?.string);
    try std.testing.expectEqualStrings(
        "You are Puny.\n\n<available_skills></available_skills>",
        messages[0].object.get("content").?.string,
    );
    try std.testing.expectEqualStrings("user", messages[1].object.get("role").?.string);
}

test "Provider.chatStreaming moves a mid-conversation system message to the start for LM Studio" {
    const body = "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen3.5-0.8b",
        .messages = &.{
            .{ .system = "You are Puny." },
            .{ .user = "review this" },
            .{ .system = "Skill: review" },
            .{ .user = "now say hi" },
        },
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, ctx.getRequestBody(), .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    try std.testing.expectEqualStrings("system", messages[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("You are Puny.\n\nSkill: review", messages[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("review this", messages[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("now say hi", messages[2].object.get("content").?.string);
}

test "Provider.chatStreaming preserves OpenAI-compatible HTTP error details" {
    const body = "{\"error\":{\"message\":\"model is temporarily unavailable\"}}";
    const ctx = try startProviderTestServer(.internal_server_error, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "test-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "muse-spark-1.2-contributor",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.internal_server_error, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
}

test "Provider.chatStreaming preserves Anthropic HTTP error details" {
    const body = "{\"type\":\"error\",\"error\":{\"message\":\"upstream unavailable\"}}";
    const ctx = try startProviderTestServer(.bad_gateway, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "test-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen3.7-max",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.bad_gateway, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
}

test "Provider.chatStreaming dispatches to the google transport for gemini models" {
    const body =
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hello Gemini\"}]}}]}\n\n" ++
        "data: {\"candidates\":[{\"content\":{\"parts\":[]},\"finishReason\":\"STOP\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "gemini-3.5-flash",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello Gemini", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming dispatches to the anthropic transport for claude models" {
    const body =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello Claude\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "minimax-m3",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqual(@as(usize, 3), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello Claude", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming dispatches to the opencode OpenAI fallback" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi from OpenAI\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "deepseek-v4-pro",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hi from OpenAI", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming dispatches to the opencode_go OpenAI fallback" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi from Go\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "deepseek-v4-pro",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hi from Go", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming dispatches to the responses transport for muse-spark" {
    const body =
        "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"Hello Spark\",\"sequence_number\":1,\"logprobs\":[]}\n\n" ++
        "data: {\"type\":\"response.completed\",\"sequence_number\":2,\"response\":{\"id\":\"resp_123\",\"object\":\"response\",\"status\":\"completed\",\"model\":\"muse-spark-1.2-contributor\",\"output\":[],\"usage\":{\"input_tokens\":5,\"output_tokens\":3,\"total_tokens\":8}}}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "muse-spark-1.2-contributor",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/responses", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 3), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello Spark", content),
        else => return error.ExpectedContentEvent,
    }
    // usage is second event, finish third
    switch (rec.events.items[1]) {
        .usage => |usage| {
            try std.testing.expectEqual(@as(i64, 5), usage.input_tokens);
            try std.testing.expectEqual(@as(i64, 3), usage.output_tokens);
        },
        else => return error.ExpectedUsageEvent,
    }
    switch (rec.events.items[2]) {
        .finish => |finish| try std.testing.expectEqualStrings("stop", finish.?),
        else => return error.ExpectedFinishEvent,
    }
}

test "Provider.chatStreaming dispatches to the opencode responses transport for muse-spark" {
    const body =
        "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"Hello Zen\",\"sequence_number\":1,\"logprobs\":[]}\n\n" ++
        "data: {\"type\":\"response.completed\",\"sequence_number\":2,\"response\":{\"id\":\"resp_123\",\"object\":\"response\",\"status\":\"completed\",\"model\":\"muse-spark-1.2\",\"output\":[],\"usage\":{\"input_tokens\":2,\"output_tokens\":4,\"total_tokens\":6}}}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "muse-spark-1.2",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/responses", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 3), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello Zen", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming preserves responses HTTP error details" {
    const body = "{\"error\":{\"message\":\"responses unavailable\"}}";
    const ctx = try startProviderTestServer(.internal_server_error, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "test-key") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "muse-spark-1.2-contributor",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.ResponseError, prov.chatStreaming(request, rec.callback()));

    const failure = prov.lastHttpFailure() orelse return error.ExpectedHttpFailure;
    try std.testing.expectEqual(std.http.Status.internal_server_error, failure.status);
    try std.testing.expectEqualStrings(body, failure.body);
    // Ensure request was to /v1/responses
    try std.testing.expectEqualStrings("/v1/responses", ctx.getRequestPath());
}

test "Provider.chatStreaming dispatches to the responses transport for gpt" {
    const body =
        "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"Hello GPT\",\"sequence_number\":1,\"logprobs\":[]}\n\n" ++
        "data: {\"type\":\"response.completed\",\"sequence_number\":2,\"response\":{\"id\":\"resp_123\",\"object\":\"response\",\"status\":\"completed\",\"model\":\"gpt-5.5\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "gpt-5.5",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/responses", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 3), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello GPT", content),
        else => return error.ExpectedContentEvent,
    }
}

test "Provider.chatStreaming dispatches to the responses transport for grok" {
    const body =
        "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"Hello Grok\",\"sequence_number\":1,\"logprobs\":[]}\n\n" ++
        "data: {\"type\":\"response.completed\",\"sequence_number\":2,\"response\":{\"id\":\"resp_123\",\"object\":\"response\",\"status\":\"completed\",\"model\":\"grok-4.5\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "grok-4.5",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/responses", ctx.getRequestPath());
    try std.testing.expectEqual(@as(usize, 3), rec.events.items.len);
    switch (rec.events.items[0]) {
        .content => |content| try std.testing.expectEqualStrings("Hello Grok", content),
        else => return error.ExpectedContentEvent,
    }
}

const ResponsesStallServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    thread: std.Thread = undefined,

    fn serve(self: *@This()) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        var chunk_buf: [1024]u8 = undefined;
        var body = request.respondStreaming(&chunk_buf, .{
            .respond_options = .{ .status = .ok },
        }) catch return;
        defer body.end() catch {};

        body.writer.writeAll("data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"content_index\":0,\"delta\":\"Hi\",\"sequence_number\":1,\"logprobs\":[]}\n\n") catch return;
        body.flush() catch return;
        self.io.sleep(.{ .nanoseconds = 5000 * std.time.ns_per_ms }, .awake) catch {};
        body.writer.writeAll("data: [DONE]\n\n") catch return;
        body.flush() catch return;
    }
};

fn startResponsesStallServer() !*ResponsesStallServer {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    const server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const ctx = try std.testing.allocator.create(ResponsesStallServer);
    errdefer std.testing.allocator.destroy(ctx);
    ctx.* = .{ .io = std.testing.io, .server = server };
    errdefer ctx.server.deinit(std.testing.io);
    ctx.thread = try std.Thread.spawn(.{}, ResponsesStallServer.serve, .{ctx});
    return ctx;
}

fn stopResponsesStallServer(ctx: *ResponsesStallServer) void {
    ctx.server.deinit(std.testing.io);
    ctx.thread.join();
    std.testing.allocator.destroy(ctx);
}

fn responsesStallServerUrl(ctx: *ResponsesStallServer) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{ctx.server.socket.address.getPort()});
}

test "chatStreaming aborts promptly when responses server stalls mid-stream after cancel for opencode" {
    const ctx = try startResponsesStallServer();
    defer stopResponsesStallServer(ctx);
    const url = try responsesStallServerUrl(ctx);
    defer std.testing.allocator.free(url);

    cancel.reset();
    defer cancel.reset();

    var prov = Provider{ .opencode = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{});
    defer trigger.join();

    const request = openai.ChatRequest{
        .model = "muse-spark-1.2-contributor",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
    const elapsed = start.untilNow(std.testing.io, .awake).nanoseconds;
    try std.testing.expect(elapsed < 2000 * std.time.ns_per_ms);
}

test "chatStreaming aborts promptly when responses server stalls mid-stream after cancel for opencode_go" {
    const ctx = try startResponsesStallServer();
    defer stopResponsesStallServer(ctx);
    const url = try responsesStallServerUrl(ctx);
    defer std.testing.allocator.free(url);

    cancel.reset();
    defer cancel.reset();

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{});
    defer trigger.join();

    const request = openai.ChatRequest{
        .model = "gpt-5.5",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
    const elapsed = start.untilNow(std.testing.io, .awake).nanoseconds;
    try std.testing.expect(elapsed < 2000 * std.time.ns_per_ms);
}

const CancelStreamingServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    thread: std.Thread = undefined,

    fn serve(self: *@This()) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        var chunk_buf: [1024]u8 = undefined;
        var body = request.respondStreaming(&chunk_buf, .{
            .respond_options = .{ .status = .ok },
        }) catch return;
        defer body.end() catch {};

        // Send the first event, then trip the app-wide cancel flag while the
        // client is waiting for the next chunk. A subsequent read must abort
        // the stream with error.Canceled instead of hanging or draining the
        // rest of the body.
        body.writer.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\n") catch return;
        body.flush() catch return;

        cancel.setCancelled();

        self.io.sleep(.{ .nanoseconds = 200 * std.time.ns_per_ms }, .awake) catch {};
        body.writer.writeAll("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n") catch return;
        body.writer.writeAll("data: [DONE]\n\n") catch return;
        body.flush() catch return;
    }
};

fn startCancelStreamingServer() !*CancelStreamingServer {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    const server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const ctx = try std.testing.allocator.create(CancelStreamingServer);
    errdefer std.testing.allocator.destroy(ctx);
    ctx.* = .{ .io = std.testing.io, .server = server };
    errdefer ctx.server.deinit(std.testing.io);
    ctx.thread = try std.Thread.spawn(.{}, CancelStreamingServer.serve, .{ctx});
    return ctx;
}

fn stopCancelStreamingServer(ctx: *CancelStreamingServer) void {
    ctx.server.deinit(std.testing.io);
    ctx.thread.join();
    std.testing.allocator.destroy(ctx);
}

fn cancelStreamingServerUrl(ctx: *CancelStreamingServer) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{ctx.server.socket.address.getPort()});
}

test "chatStreaming aborts the stream when the app cancel flag is already set" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    cancel.setCancelled();
    defer cancel.reset();

    const request = openai.ChatRequest{
        .model = "qwen2.5-7b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
    try std.testing.expectEqual(@as(usize, 0), rec.events.items.len);
}

test "chatStreaming aborts an in-flight stream when the app cancel flag fires mid-stream" {
    const ctx = try startCancelStreamingServer();
    defer stopCancelStreamingServer(ctx);
    const url = try cancelStreamingServerUrl(ctx);
    defer std.testing.allocator.free(url);

    cancel.reset();
    defer cancel.reset();

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "qwen2.5-7b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
}

const StallServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    thread: std.Thread = undefined,

    fn serve(self: *@This()) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        var chunk_buf: [1024]u8 = undefined;
        var body = request.respondStreaming(&chunk_buf, .{
            .respond_options = .{ .status = .ok },
        }) catch return;
        defer body.end() catch {};

        body.writer.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\n") catch return;
        body.flush() catch return;
        // Stall for 5s - the watcher must interrupt the blocked read promptly
        self.io.sleep(.{ .nanoseconds = 5000 * std.time.ns_per_ms }, .awake) catch {};
        body.writer.writeAll("data: [DONE]\n\n") catch return;
        body.flush() catch return;
    }
};

fn startStallServer() !*StallServer {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    const server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const ctx = try std.testing.allocator.create(StallServer);
    errdefer std.testing.allocator.destroy(ctx);
    ctx.* = .{ .io = std.testing.io, .server = server };
    errdefer ctx.server.deinit(std.testing.io);
    ctx.thread = try std.Thread.spawn(.{}, StallServer.serve, .{ctx});
    return ctx;
}

fn stopStallServer(ctx: *StallServer) void {
    ctx.server.deinit(std.testing.io);
    ctx.thread.join();
    std.testing.allocator.destroy(ctx);
}

fn stallServerUrl(ctx: *StallServer) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{ctx.server.socket.address.getPort()});
}

const CancelTrigger = struct {
    fn run() void {
        std.testing.io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};
        cancel.setCancelled();
    }
};

test "chatStreaming aborts promptly when server stalls mid-stream after cancel" {
    const ctx = try startStallServer();
    defer stopStallServer(ctx);
    const url = try stallServerUrl(ctx);
    defer std.testing.allocator.free(url);

    cancel.reset();
    defer cancel.reset();

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{});
    defer trigger.join();

    const request = openai.ChatRequest{
        .model = "qwen2.5-7b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
    const elapsed = start.untilNow(std.testing.io, .awake).nanoseconds;
    // Must abort well before the 5s stall completes - watcher closes socket within ~10ms
    try std.testing.expect(elapsed < 2000 * std.time.ns_per_ms);
}

const StallErrorServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    thread: std.Thread = undefined,

    fn serve(self: *@This()) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        var chunk_buf: [1024]u8 = undefined;
        var body = request.respondStreaming(&chunk_buf, .{
            .respond_options = .{ .status = .internal_server_error },
        }) catch return;
        defer body.end() catch {};

        body.writer.writeAll("{\"error\":{\"message\":\"partial") catch return;
        body.flush() catch return;
        // Stall for 5s - the watcher must interrupt the blocked read promptly
        self.io.sleep(.{ .nanoseconds = 5000 * std.time.ns_per_ms }, .awake) catch {};
        body.writer.writeAll(" failure\"}}") catch return;
        body.flush() catch return;
    }
};

fn startStallErrorServer() !*StallErrorServer {
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    const server = std.Io.net.IpAddress.listen(&address, std.testing.io, .{}) catch return error.ListenFailed;
    const ctx = try std.testing.allocator.create(StallErrorServer);
    errdefer std.testing.allocator.destroy(ctx);
    ctx.* = .{ .io = std.testing.io, .server = server };
    errdefer ctx.server.deinit(std.testing.io);
    ctx.thread = try std.Thread.spawn(.{}, StallErrorServer.serve, .{ctx});
    return ctx;
}

fn stopStallErrorServer(ctx: *StallErrorServer) void {
    ctx.server.deinit(std.testing.io);
    ctx.thread.join();
    std.testing.allocator.destroy(ctx);
}

fn stallErrorServerUrl(ctx: *StallErrorServer) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{ctx.server.socket.address.getPort()});
}

test "chatStreaming aborts promptly when server stalls draining a non-success body after cancel" {
    const ctx = try startStallErrorServer();
    defer stopStallErrorServer(ctx);
    const url = try stallErrorServerUrl(ctx);
    defer std.testing.allocator.free(url);

    cancel.reset();
    defer cancel.reset();

    var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const trigger = try std.Thread.spawn(.{}, CancelTrigger.run, .{});
    defer trigger.join();

    const request = openai.ChatRequest{
        .model = "qwen2.5-7b",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Canceled, prov.chatStreaming(request, rec.callback()));
    const elapsed = start.untilNow(std.testing.io, .awake).nanoseconds;
    // Must abort well before the 5s stall completes - the cancellation watcher
    // must also interrupt a blocked read while draining a non-success body.
    try std.testing.expect(elapsed < 2000 * std.time.ns_per_ms);
}

test "chatStreamingOpenAi normalizes trailing slash in base_url" {
    const body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const base_urls = [_][]const u8{ "", "/", "/v1", "/v1/" };
    for (base_urls) |suffix| {
        const ctx = try startProviderTestServer(.ok, body);
        defer stopProviderTestServer(ctx);
        const base = try providerTestUrl(ctx);
        defer std.testing.allocator.free(base);
        const url = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}", .{ base, suffix });
        defer std.testing.allocator.free(url);

        var prov = Provider{ .lmstudio = client.Client.init(std.testing.allocator, std.testing.io, "") };
        defer prov.deinit();
        prov.setConfig(.{ .base_url = url });

        var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer rec_state.deinit();
        var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

        const request = openai.ChatRequest{
            .model = "qwen2.5-7b",
            .messages = &.{.{ .user = "hi" }},
            .tools = &.{},
        };
        try prov.chatStreaming(request, rec.callback());
        try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    }
}

test "Provider.chatStreaming sends the full session id header on the OpenAI transport" {
    const body =
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ctx = try startProviderTestServer(.ok, body);
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url, .session_id = "363313fc-7071-4450-bcc2-bd3eaaf93886" });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "deepseek-v4-pro",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/chat/completions", ctx.getRequestPath());
    try std.testing.expectEqualStrings("363313fc-7071-4450-bcc2-bd3eaaf93886", ctx.getSessionHeader());
}

test "Provider.chatStreaming sends the full session id header on the Anthropic transport" {
    const ctx = try startProviderTestServer(.ok, "data: [DONE]\n\n");
    defer stopProviderTestServer(ctx);
    const url = try providerTestUrl(ctx);
    defer std.testing.allocator.free(url);

    var prov = Provider{ .opencode_go = client.Client.init(std.testing.allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.setConfig(.{ .base_url = url, .session_id = "363313fc-7071-4450-bcc2-bd3eaaf93886" });

    var rec_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer rec_state.deinit();
    var rec = TestRecorder{ .events = .empty, .allocator = rec_state.allocator() };

    const request = openai.ChatRequest{
        .model = "minimax-m3",
        .messages = &.{.{ .user = "hi" }},
        .tools = &.{},
    };
    try prov.chatStreaming(request, rec.callback());

    try std.testing.expectEqualStrings("/v1/messages", ctx.getRequestPath());
    try std.testing.expectEqualStrings("363313fc-7071-4450-bcc2-bd3eaaf93886", ctx.getSessionHeader());
}

test "Provider routes llama through its in-process client" {
    if (@import("build_options").llama) return error.SkipZigTest;
    var prov = Provider{ .llama = llama.Client.init(std.testing.allocator, std.testing.io, llama.default_models_dir) };
    defer prov.deinit();
    prov.setConfig(.{});
    try std.testing.expectError(error.LlamaNotBuilt, prov.listModels());
    try std.testing.expectEqual(ContextLookup.not_loaded, prov.contextLength("local:x.gguf", .default));
    try std.testing.expect(prov.lastHttpFailure() == null);
    try std.testing.expect(try prov.modelPricing(std.testing.allocator, "local:x.gguf") == null);
}
