const std = @import("std");
const cli = @import("../cli/args.zig");
const config = @import("../config/config.zig");
const provider = @import("provider.zig");
const http_client = @import("client.zig");
const mock = @import("mock.zig");
const opencode_zen = @import("opencode_zen.zig");
const opencode_go = @import("opencode_go.zig");
const copilot = @import("copilot.zig");
const unsloth = @import("unsloth.zig");
const ollama_cloud = @import("ollama_cloud.zig");
const llama = @import("llama.zig");

const ModelProvider = provider.ModelProvider;

pub fn effectiveProvider(parsed: cli.Options, cfg: config.Config) !ModelProvider {
    if (parsed.provider) |p| {
        return provider.parseModelProvider(p) orelse error.InvalidProvider;
    }
    return cfg.provider;
}

pub fn baseUrlFor(model_provider: ModelProvider, parsed: cli.Options, cfg: config.Config) []const u8 {
    if (providerHasFixedUrl(model_provider)) return defaultProviderUrl(model_provider);
    if (parsed.url) |url| return url;
    const entry = cfg.providerEntryConst(model_provider);
    if (entry.url.len > 0) return entry.url;
    return defaultProviderUrl(model_provider);
}

pub fn resolveApiKey(
    allocator: std.mem.Allocator,
    io: std.Io,
    parsed: cli.Options,
    cfg: config.Config,
    effective_provider: provider.ModelProvider,
    api_key_env: ?[]const u8,
) ![]const u8 {
    if (parsed.api_key) |key| return key;

    if (parsed.api_key_file) |path| {
        const cwd = std.Io.Dir.cwd();
        const data = try cwd.readFileAlloc(io, path, allocator, std.Io.Limit.limited(1024));
        return std.mem.trim(u8, data, &std.ascii.whitespace);
    }

    if (api_key_env) |key| return key;

    if (effective_provider == .mock or effective_provider == .llama) return "";
    return cfg.providerEntryConst(effective_provider).apiKey orelse "";
}

/// API key from the environment: PUNY_API_KEY, else the variable Ollama's own
/// tooling uses for its cloud API.
pub fn apiKeyEnv(environ_map: *const std.process.Environ.Map, selected_provider: ModelProvider) ?[]const u8 {
    if (environ_map.get("PUNY_API_KEY")) |key| return key;
    if (selected_provider == .ollama_cloud) return environ_map.get("OLLAMA_API_KEY");
    return null;
}

/// Names of the variables that supply a provider's credentials, for key hints.
pub fn apiKeyEnvNames(selected_provider: ModelProvider) []const u8 {
    return switch (selected_provider) {
        .ollama_cloud => "PUNY_API_KEY/OLLAMA_API_KEY",
        .copilot => "PUNY_API_KEY/GITHUB_COPILOT_OAUTH_TOKEN",
        else => "PUNY_API_KEY",
    };
}

/// True when a real (non-mock) provider that needs an API key has none, so
/// callers can stop with a hint instead of sending unauthenticated requests.
pub fn missingRequiredApiKey(is_mock: bool, selected_provider: ModelProvider, api_key: []const u8) bool {
    if (is_mock or api_key.len > 0) return false;
    return selected_provider == .opencode_zen or
        selected_provider == .opencode_go or
        selected_provider == .ollama_cloud;
}

pub fn providerHasFixedUrl(selectedProvider: provider.ModelProvider) bool {
    return selectedProvider == .opencode_zen or
        selectedProvider == .opencode_go or
        selectedProvider == .copilot or
        selectedProvider == .ollama_cloud or
        selectedProvider == .mock;
}

pub fn defaultProviderUrl(selectedProvider: provider.ModelProvider) []const u8 {
    if (selectedProvider == .opencode_zen) return opencode_zen.default_base_url;
    if (selectedProvider == .opencode_go) return opencode_go.default_base_url;
    if (selectedProvider == .copilot) return copilot.default_base_url;
    if (selectedProvider == .unsloth) return config.default_unsloth_url;
    if (selectedProvider == .ollama) return config.default_ollama_url;
    if (selectedProvider == .ollama_cloud) return ollama_cloud.default_base_url;
    if (selectedProvider == .llama) return llama.default_models_dir;
    if (selectedProvider == .mock) return "-";
    return config.default_lm_studio_url;
}

/// OpenCode groups requests by conversation through a session header, so only
/// its clients carry the session id. Other providers ignore it.
pub fn applySessionId(prov: *provider.Provider, session_id: []const u8) void {
    if (session_id.len == 0) return;
    switch (prov.*) {
        .opencode, .opencode_go => |*c| c.session_id = session_id,
        else => {},
    }
}

pub fn createProvider(
    is_mock: bool,
    prov: ModelProvider,
    url: []const u8,
    api_key: []const u8,
    arena: std.mem.Allocator,
    io: std.Io,
    session_id: []const u8,
) provider.Provider {
    var created = createClient(is_mock, prov, url, api_key, arena, io);
    applySessionId(&created, session_id);
    applyApiKeyEnvNames(&created, prov);
    return created;
}

/// Tells the client which key variables its provider reads, so an auth failure
/// hints at the ones that actually apply.
fn applyApiKeyEnvNames(prov_client: *provider.Provider, selected_provider: ModelProvider) void {
    const names = apiKeyEnvNames(selected_provider);
    switch (prov_client.*) {
        .lmstudio, .opencode, .opencode_go, .ollama, .ollama_cloud => |*c| c.api_key_env_names = names,
        .copilot => |*c| c.inner.api_key_env_names = names,
        .unsloth => |*c| c.inner.api_key_env_names = names,
        .mock, .llama => {},
    }
}

fn createClient(
    is_mock: bool,
    prov: ModelProvider,
    url: []const u8,
    api_key: []const u8,
    arena: std.mem.Allocator,
    io: std.Io,
) provider.Provider {
    if (is_mock) return .{ .mock = mock.MockClient.init(arena, io) };
    switch (prov) {
        .lmstudio => {
            var c = http_client.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .lmstudio = c };
        },
        .opencode_zen => {
            var c = http_client.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .opencode = c };
        },
        .opencode_go => {
            var c = http_client.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .opencode_go = c };
        },
        .copilot => {
            var c = copilot.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .copilot = c };
        },
        .unsloth => {
            var c = unsloth.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .unsloth = c };
        },
        .ollama => {
            var c = http_client.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .ollama = c };
        },
        .ollama_cloud => {
            var c = http_client.Client.init(arena, io, api_key);
            c.withBaseUrl(url);
            return .{ .ollama_cloud = c };
        },
        .llama => {
            return .{ .llama = llama.Client.init(arena, io, url) };
        },
        .mock => {
            return .{ .mock = mock.MockClient.init(arena, io) };
        },
    }
}

pub fn ensureCopilotAuth(
    arena: std.mem.Allocator,
    io: std.Io,
    init: std.process.Init,
    cfg: *config.Config,
    stdout_writer: *std.Io.Writer,
    prov: *provider.Provider,
) !void {
    const client = prov.asCopilot() orelse return;
    if (client.github_token.len > 0) return;

    if (try copilot.discoverGithubToken(arena, io, init.environ_map)) |token| {
        client.setGithubToken(token);
        return;
    }

    const token = (try copilot.deviceLogin(client, stdout_writer)) orelse return error.MissingApiKey;
    client.setGithubToken(token);

    cfg.providerEntry(.copilot).apiKey = try arena.dupe(u8, token);
    cfg.providerEntry(.copilot).stored_blob = null;
    config.save(arena, io, cfg.*, init.environ_map) catch |err| {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
        const stderr_writer = &stderr_file_writer.interface;
        stderr_writer.print(
            "Warning: could not persist GitHub Copilot token: {s}\n",
            .{@errorName(err)},
        ) catch {};
        stderr_writer.flush() catch {};
    };
}

/// The key to rebuild `prov` with. `ensureCopilotAuth` may have discovered a
/// GitHub token that no config or flag holds, so `resolveApiKey` comes back
/// empty for it; carry that token over instead of dropping it.
pub fn retainedApiKey(prov: *provider.Provider, resolved: []const u8) []const u8 {
    if (resolved.len > 0) return resolved;
    const client = prov.asCopilot() orelse return resolved;
    return client.github_token;
}

test "createProvider returns mock for mock flag or provider name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var by_flag = createProvider(true, .lmstudio, "http://example", "", allocator, std.testing.io, "");
    defer by_flag.deinit();
    try std.testing.expectEqual(std.meta.activeTag(by_flag), std.meta.Tag(provider.Provider).mock);

    var by_name = createProvider(false, .mock, "-", "", allocator, std.testing.io, "");
    defer by_name.deinit();
    try std.testing.expectEqual(std.meta.activeTag(by_name), std.meta.Tag(provider.Provider).mock);
}

test "apiKeyEnv reads PUNY_API_KEY for every provider" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(apiKeyEnv(&env, .lmstudio) == null);

    try env.put("PUNY_API_KEY", "puny-key");
    try std.testing.expectEqualStrings("puny-key", apiKeyEnv(&env, .lmstudio).?);
    try std.testing.expectEqualStrings("puny-key", apiKeyEnv(&env, .ollama_cloud).?);
}

test "apiKeyEnv falls back to OLLAMA_API_KEY only for ollama_cloud" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OLLAMA_API_KEY", "ollama-key");

    try std.testing.expectEqualStrings("ollama-key", apiKeyEnv(&env, .ollama_cloud).?);
    try std.testing.expect(apiKeyEnv(&env, .ollama) == null);
    try std.testing.expect(apiKeyEnv(&env, .opencode_go) == null);

    try env.put("PUNY_API_KEY", "puny-key");
    try std.testing.expectEqualStrings("puny-key", apiKeyEnv(&env, .ollama_cloud).?);
}

test "apiKeyEnvNames lists the variables that supply credentials" {
    try std.testing.expectEqualStrings("PUNY_API_KEY", apiKeyEnvNames(.opencode_go));
    try std.testing.expectEqualStrings("PUNY_API_KEY/OLLAMA_API_KEY", apiKeyEnvNames(.ollama_cloud));
    try std.testing.expectEqualStrings("PUNY_API_KEY/GITHUB_COPILOT_OAUTH_TOKEN", apiKeyEnvNames(.copilot));
}

test "resolveApiKey uses CLI key over env and config" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const parsed = cli.Options{ .api_key = "cli-key" };
    const key = try resolveApiKey(allocator, undefined, parsed, cfg, .lmstudio, "env-key");
    try std.testing.expectEqualStrings("cli-key", key);
}

test "resolveApiKey uses env key over config" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const parsed = cli.Options{};
    const key = try resolveApiKey(allocator, undefined, parsed, cfg, .lmstudio, "env-key");
    try std.testing.expectEqualStrings("env-key", key);
}

test "resolveApiKey falls back to config key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const parsed = cli.Options{};
    const key = try resolveApiKey(allocator, undefined, parsed, cfg, .lmstudio, null);
    try std.testing.expectEqualStrings("config-key", key);
}

test "resolveApiKey reads and trims api key file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "key.txt", .data = "file-key\n" });

    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "key.txt" });

    const cfg = config.Config{};
    const parsed = cli.Options{ .api_key_file = path };
    const key = try resolveApiKey(allocator, std.testing.io, parsed, cfg, .lmstudio, "env-key");
    try std.testing.expectEqualStrings("file-key", key);
}

test "effectiveProvider precedence" {
    const cfg_default = config.Config{};
    try std.testing.expectEqual(.lmstudio, try effectiveProvider(.{}, cfg_default));

    const cfg_opencode = config.Config{ .provider = .opencode_zen };
    try std.testing.expectEqual(.opencode_zen, try effectiveProvider(.{}, cfg_opencode));

    const parsed_flag = cli.Options{ .provider = "opencode_zen" };
    try std.testing.expectEqual(.opencode_zen, try effectiveProvider(parsed_flag, config.Config{ .provider = .lmstudio }));
}

test "baseUrlFor uses CLI url for lmstudio only" {
    const cfg = config.Config{};
    const parsed = cli.Options{ .url = "http://cli.example" };
    try std.testing.expectEqualStrings("http://cli.example", baseUrlFor(.lmstudio, parsed, cfg));
    try std.testing.expectEqualStrings(opencode_zen.default_base_url, baseUrlFor(.opencode_zen, parsed, cfg));
    try std.testing.expectEqualStrings(opencode_go.default_base_url, baseUrlFor(.opencode_go, parsed, cfg));
    try std.testing.expectEqualStrings(copilot.default_base_url, baseUrlFor(.copilot, parsed, cfg));
    try std.testing.expectEqualStrings("-", baseUrlFor(.mock, parsed, cfg));
}

test "baseUrlFor uses per-provider url" {
    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).url = "http://config-lmstudio";
    try std.testing.expectEqualStrings("http://config-lmstudio", baseUrlFor(.lmstudio, .{}, cfg));
    try std.testing.expectEqualStrings(opencode_zen.default_base_url, baseUrlFor(.opencode_zen, .{}, cfg));
}

test "baseUrlFor returns provider defaults" {
    const cfg = config.Config{};
    try std.testing.expectEqualStrings("http://127.0.0.1:1234", baseUrlFor(.lmstudio, .{}, cfg));
    try std.testing.expectEqualStrings(opencode_zen.default_base_url, baseUrlFor(.opencode_zen, .{}, cfg));
    try std.testing.expectEqualStrings(opencode_go.default_base_url, baseUrlFor(.opencode_go, .{}, cfg));
    try std.testing.expectEqualStrings("-", baseUrlFor(.mock, .{}, cfg));
}

test "baseUrlFor resolves unsloth urls from CLI, config, then its own default" {
    var cfg = config.Config{};
    try std.testing.expectEqualStrings("http://127.0.0.1:8888", baseUrlFor(.unsloth, .{}, cfg));

    cfg.providerEntry(.unsloth).url = "";
    try std.testing.expectEqualStrings("http://127.0.0.1:8888", baseUrlFor(.unsloth, .{}, cfg));

    cfg.providerEntry(.unsloth).url = "http://gpu-box:8888";
    try std.testing.expectEqualStrings("http://gpu-box:8888", baseUrlFor(.unsloth, .{}, cfg));
    try std.testing.expectEqualStrings("http://cli.example", baseUrlFor(.unsloth, .{ .url = "http://cli.example" }, cfg));
}

test "baseUrlFor resolves ollama urls from CLI, config, then its own default" {
    var cfg = config.Config{};
    try std.testing.expectEqualStrings("http://127.0.0.1:11434", baseUrlFor(.ollama, .{}, cfg));

    cfg.providerEntry(.ollama).url = "";
    try std.testing.expectEqualStrings("http://127.0.0.1:11434", baseUrlFor(.ollama, .{}, cfg));

    cfg.providerEntry(.ollama).url = "http://gpu-box:11434";
    try std.testing.expectEqualStrings("http://gpu-box:11434", baseUrlFor(.ollama, .{}, cfg));
    try std.testing.expectEqualStrings("http://cli.example", baseUrlFor(.ollama, .{ .url = "http://cli.example" }, cfg));
}

test "ollama url is configurable and defaults to the local server" {
    try std.testing.expect(!providerHasFixedUrl(.ollama));
    try std.testing.expectEqualStrings("http://127.0.0.1:11434", defaultProviderUrl(.ollama));
}

test "ollama_cloud url is fixed at ollama.com" {
    try std.testing.expect(providerHasFixedUrl(.ollama_cloud));
    try std.testing.expectEqualStrings(ollama_cloud.default_base_url, defaultProviderUrl(.ollama_cloud));

    var cfg = config.Config{};
    cfg.providerEntry(.ollama_cloud).url = "http://stale.example";
    const parsed = cli.Options{ .url = "http://cli.example" };
    try std.testing.expectEqualStrings("https://ollama.com", baseUrlFor(.ollama_cloud, parsed, cfg));
}

test "missingRequiredApiKey flags key-gated providers without a key" {
    try std.testing.expect(missingRequiredApiKey(false, .opencode_zen, ""));
    try std.testing.expect(missingRequiredApiKey(false, .opencode_go, ""));
    try std.testing.expect(!missingRequiredApiKey(false, .opencode_go, "sk-go-key"));
    try std.testing.expect(missingRequiredApiKey(false, .ollama_cloud, ""));
    try std.testing.expect(!missingRequiredApiKey(false, .ollama_cloud, "ollama-key"));
    try std.testing.expect(!missingRequiredApiKey(false, .ollama, ""));
    try std.testing.expect(!missingRequiredApiKey(false, .lmstudio, ""));
    try std.testing.expect(!missingRequiredApiKey(false, .unsloth, ""));
    try std.testing.expect(!missingRequiredApiKey(false, .copilot, ""));
    try std.testing.expect(!missingRequiredApiKey(true, .opencode_go, ""));
}

test "unsloth url is configurable and defaults to the local server" {
    try std.testing.expect(!providerHasFixedUrl(.unsloth));
    try std.testing.expectEqualStrings("http://127.0.0.1:8888", defaultProviderUrl(.unsloth));
}

test "defaultProviderUrl returns provider-specific defaults" {
    try std.testing.expectEqualStrings(config.default_lm_studio_url, defaultProviderUrl(.lmstudio));
    try std.testing.expectEqualStrings(opencode_zen.default_base_url, defaultProviderUrl(.opencode_zen));
    try std.testing.expectEqualStrings(opencode_go.default_base_url, defaultProviderUrl(.opencode_go));
    try std.testing.expectEqualStrings(copilot.default_base_url, defaultProviderUrl(.copilot));
    try std.testing.expectEqualStrings(llama.default_models_dir, defaultProviderUrl(.llama));
    try std.testing.expectEqualStrings("-", defaultProviderUrl(.mock));
}

test "providerHasFixedUrl for opencode, opencode-go, copilot and mock" {
    try std.testing.expect(providerHasFixedUrl(.opencode_zen));
    try std.testing.expect(providerHasFixedUrl(.opencode_go));
    try std.testing.expect(providerHasFixedUrl(.copilot));
    try std.testing.expect(providerHasFixedUrl(.mock));
    try std.testing.expect(!providerHasFixedUrl(.lmstudio));
}

test "effectiveProvider accepts legacy aliases and rejects invalid providers" {
    try std.testing.expectEqual(.opencode_zen, try effectiveProvider(.{ .provider = "opencode" }, .{}));
    try std.testing.expectEqual(.opencode_go, try effectiveProvider(.{ .provider = "opencode-go" }, .{}));
    try std.testing.expectError(error.InvalidProvider, effectiveProvider(.{ .provider = "not_a_provider" }, .{}));
}

test "resolveApiKey returns empty for the mock provider" {
    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const parsed = cli.Options{};
    const key = try resolveApiKey(std.testing.allocator, undefined, parsed, cfg, .mock, null);
    try std.testing.expectEqualStrings("", key);
}

test "resolveApiKey returns empty for the llama provider" {
    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const key = try resolveApiKey(std.testing.allocator, undefined, cli.Options{}, cfg, .llama, null);
    try std.testing.expectEqualStrings("", key);
}

test "resolveApiKey errors when the api key file is missing" {
    const parsed = cli.Options{ .api_key_file = ".zig-cache/tmp/missing-key-file.txt" };
    try std.testing.expectError(error.FileNotFound, resolveApiKey(std.testing.allocator, std.testing.io, parsed, config.Config{}, .lmstudio, null));
}

test "resolveApiKey prefers the api key file over env and config" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "key.txt", .data = "  file-key  \n" });

    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "key.txt" });

    var cfg = config.Config{};
    cfg.providerEntry(.lmstudio).apiKey = "config-key";
    const parsed = cli.Options{ .api_key_file = path };
    const key = try resolveApiKey(allocator, std.testing.io, parsed, cfg, .lmstudio, "env-key");
    try std.testing.expectEqualStrings("file-key", key);
}

test "createProvider builds each provider type" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    {
        var prov = createProvider(false, .lmstudio, "http://lm", "key-1", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).lmstudio);
        try std.testing.expectEqualStrings("http://lm", prov.lmstudio.base_url);
        try std.testing.expectEqualStrings("key-1", prov.lmstudio.api_key);
    }

    {
        var prov = createProvider(false, .opencode_zen, "http://zen", "key-2", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).opencode);
        try std.testing.expectEqualStrings("http://zen", prov.opencode.base_url);
        try std.testing.expectEqualStrings("key-2", prov.opencode.api_key);
    }

    {
        var prov = createProvider(false, .opencode_go, "http://go", "key-3", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).opencode_go);
        try std.testing.expectEqualStrings("http://go", prov.opencode_go.base_url);
        try std.testing.expectEqualStrings("key-3", prov.opencode_go.api_key);
    }

    {
        var prov = createProvider(false, .copilot, "http://copilot", "key-4", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).copilot);
        try std.testing.expectEqualStrings("http://copilot", prov.copilot.inner.base_url);
        try std.testing.expectEqualStrings("key-4", prov.copilot.github_token);
    }

    {
        var prov = createProvider(false, .unsloth, "http://unsloth", "sk-unsloth-5", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).unsloth);
        try std.testing.expectEqualStrings("http://unsloth", prov.unsloth.inner.base_url);
        try std.testing.expectEqualStrings("sk-unsloth-5", prov.unsloth.inner.api_key);
    }

    {
        var prov = createProvider(false, .ollama, "http://ollama", "", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).ollama);
        try std.testing.expectEqualStrings("http://ollama", prov.ollama.base_url);
        try std.testing.expectEqualStrings("", prov.ollama.api_key);
    }

    {
        var prov = createProvider(false, .ollama_cloud, "http://ollama-cloud", "ollama-key-7", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).ollama_cloud);
        try std.testing.expectEqualStrings("http://ollama-cloud", prov.ollama_cloud.base_url);
        try std.testing.expectEqualStrings("ollama-key-7", prov.ollama_cloud.api_key);
    }
}

test "createProvider tells each client which key variables its provider uses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    {
        var prov = createProvider(false, .ollama_cloud, "https://ollama.com", "key", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqualStrings("PUNY_API_KEY/OLLAMA_API_KEY", prov.ollama_cloud.api_key_env_names);
    }

    {
        var prov = createProvider(false, .ollama, "http://ollama", "", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqualStrings("PUNY_API_KEY", prov.ollama.api_key_env_names);
    }

    {
        var prov = createProvider(false, .unsloth, "http://unsloth", "", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqualStrings("PUNY_API_KEY", prov.unsloth.inner.api_key_env_names);
    }

    {
        var prov = createProvider(false, .copilot, "http://copilot", "gho_x", allocator, std.testing.io, "");
        defer prov.deinit();
        try std.testing.expectEqualStrings("PUNY_API_KEY/GITHUB_COPILOT_OAUTH_TOKEN", prov.copilot.inner.api_key_env_names);
    }
}

test "createProvider builds the llama provider over the models dir" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var prov = createProvider(false, .llama, "/models", "", arena_state.allocator(), std.testing.io, "");
    defer prov.deinit();
    try std.testing.expectEqual(std.meta.activeTag(prov), std.meta.Tag(provider.Provider).llama);
    try std.testing.expectEqualStrings("/models", prov.llama.models_dir);
}

test "ensureCopilotAuth no-ops for non-copilot providers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = provider.Provider{ .mock = mock.MockClient.init(allocator, std.testing.io) };
    defer prov.deinit();

    try ensureCopilotAuth(allocator, std.testing.io, undefined, undefined, undefined, &prov);
}

test "ensureCopilotAuth skips when the github token is already set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = provider.Provider{ .copilot = copilot.Client.init(allocator, std.testing.io, "gho_present") };
    defer prov.deinit();

    try ensureCopilotAuth(allocator, std.testing.io, undefined, undefined, undefined, &prov);
    try std.testing.expectEqualStrings("gho_present", prov.copilot.github_token);
}

test "ensureCopilotAuth discovers a github token from the environment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("GITHUB_COPILOT_OAUTH_TOKEN", "gho_discovered");

    const init = std.process.Init{
        .minimal = undefined,
        .arena = undefined,
        .gpa = undefined,
        .io = undefined,
        .environ_map = &env,
        .preopens = undefined,
    };

    var prov = provider.Provider{ .copilot = copilot.Client.init(allocator, std.testing.io, "") };
    defer prov.deinit();

    var cfg = config.Config{};
    try ensureCopilotAuth(allocator, std.testing.io, init, &cfg, undefined, &prov);
    try std.testing.expectEqualStrings("gho_discovered", prov.copilot.github_token);
}

test "createProvider tags only the OpenCode clients with the session id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    {
        var prov = createProvider(false, .opencode_zen, "http://zen", "key", allocator, std.testing.io, "9f1c2b3a");
        defer prov.deinit();
        try std.testing.expectEqualStrings("9f1c2b3a", prov.opencode.session_id.?);
    }

    {
        var prov = createProvider(false, .opencode_go, "http://go", "key", allocator, std.testing.io, "9f1c2b3a");
        defer prov.deinit();
        try std.testing.expectEqualStrings("9f1c2b3a", prov.opencode_go.session_id.?);
    }

    {
        var prov = createProvider(false, .lmstudio, "http://lm", "key", allocator, std.testing.io, "9f1c2b3a");
        defer prov.deinit();
        try std.testing.expect(prov.lmstudio.session_id == null);
    }
}

test "applySessionId retags OpenCode clients and leaves others alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = createProvider(false, .opencode_go, "http://go", "key", allocator, std.testing.io, "first-id");
    defer prov.deinit();

    applySessionId(&prov, "second-id");
    try std.testing.expectEqualStrings("second-id", prov.opencode_go.session_id.?);

    applySessionId(&prov, "");
    try std.testing.expectEqualStrings("second-id", prov.opencode_go.session_id.?);

    var other = createProvider(false, .lmstudio, "http://lm", "key", allocator, std.testing.io, "");
    defer other.deinit();
    applySessionId(&other, "second-id");
    try std.testing.expect(other.lmstudio.session_id == null);
}

test "retainedApiKey keeps a discovered copilot token when none is configured" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = provider.Provider{ .copilot = copilot.Client.init(allocator, std.testing.io, "") };
    defer prov.deinit();
    prov.copilot.setGithubToken("gho_discovered");

    try std.testing.expectEqualStrings("gho_discovered", retainedApiKey(&prov, ""));
}

test "retainedApiKey prefers a freshly resolved key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = provider.Provider{ .copilot = copilot.Client.init(allocator, std.testing.io, "gho_old") };
    defer prov.deinit();

    try std.testing.expectEqualStrings("gho_new", retainedApiKey(&prov, "gho_new"));
}

test "retainedApiKey leaves other providers' keys alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var prov = provider.Provider{ .mock = mock.MockClient.init(allocator, std.testing.io) };
    defer prov.deinit();

    try std.testing.expectEqualStrings("", retainedApiKey(&prov, ""));
}
