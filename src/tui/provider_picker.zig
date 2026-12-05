const std = @import("std");
const list_picker = @import("list_picker.zig");
const provider = @import("../providers/provider.zig");
const ModelProvider = provider.ModelProvider;

pub const ProviderOption = struct {
    id: ModelProvider,
    display_name: []const u8,
};

/// Picker items for `providers`. Mock is never offered, and llama.cpp only
/// when this build links it.
pub fn buildProviderItems(arena: std.mem.Allocator, providers: []const ProviderOption, llama_built: bool) !std.ArrayList(list_picker.Item) {
    var items: std.ArrayList(list_picker.Item) = .empty;
    errdefer items.deinit(arena);

    for (providers) |p| {
        if (p.id == .mock) continue;
        if (p.id == .llama and !llama_built) continue;
        try items.append(arena, .{
            .value = try arena.dupe(u8, @tagName(p.id)),
            .label = try arena.dupe(u8, p.display_name),
        });
    }

    return items;
}

pub fn selectProviderInteractive(
    arena: std.mem.Allocator,
    io: std.Io,
    init: std.process.Init,
) !?ModelProvider {
    _ = init;
    const default_providers = comptime getDefaultProviders();
    var items = try buildProviderItems(arena, &default_providers, @import("build_options").llama);
    defer items.deinit(arena);

    const picked = try list_picker.selectFromList(arena, io, "Select a provider (Use arrow keys to navigate, Enter to select, 'q' to quit):", items.items) orelse return null;
    const e = std.meta.stringToEnum(ModelProvider, picked) orelse return null;
    return e;
}

fn getDefaultProviders() [9]ProviderOption {
    return .{
        .{ .id = .lmstudio, .display_name = "LM Studio" },
        .{ .id = .opencode_zen, .display_name = "OpenCode Zen" },
        .{ .id = .opencode_go, .display_name = "OpenCode Go" },
        .{ .id = .copilot, .display_name = "GitHub Copilot" },
        .{ .id = .unsloth, .display_name = "Unsloth" },
        .{ .id = .ollama, .display_name = "Ollama" },
        .{ .id = .ollama_cloud, .display_name = "Ollama Cloud" },
        .{ .id = .llama, .display_name = "llama.cpp" },
        .{ .id = .mock, .display_name = "Mock" },
    };
}

test "getDefaultProviders returns nine known providers" {
    const providers = comptime getDefaultProviders();
    try std.testing.expectEqual(@as(usize, 9), providers.len);
    try std.testing.expectEqualStrings("lmstudio", @tagName(providers[0].id));
    try std.testing.expectEqualStrings("opencode_zen", @tagName(providers[1].id));
    try std.testing.expectEqualStrings("opencode_go", @tagName(providers[2].id));
    try std.testing.expectEqualStrings("copilot", @tagName(providers[3].id));
    try std.testing.expectEqualStrings("unsloth", @tagName(providers[4].id));
    try std.testing.expectEqualStrings("ollama", @tagName(providers[5].id));
    try std.testing.expectEqualStrings("ollama_cloud", @tagName(providers[6].id));
    try std.testing.expectEqualStrings("llama", @tagName(providers[7].id));
    try std.testing.expectEqualStrings("mock", @tagName(providers[8].id));
    try std.testing.expectEqualStrings("LM Studio", providers[0].display_name);
    try std.testing.expectEqualStrings("Unsloth", providers[4].display_name);
    try std.testing.expectEqualStrings("Ollama", providers[5].display_name);
    try std.testing.expectEqualStrings("Ollama Cloud", providers[6].display_name);
    try std.testing.expectEqualStrings("llama.cpp", providers[7].display_name);
    try std.testing.expectEqualStrings("Mock", providers[8].display_name);
}

test "buildProviderItems creates list picker items" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const providers = comptime getDefaultProviders();
    var items = try buildProviderItems(arena, &providers, true);
    defer items.deinit(arena);

    // Mock is deliberately excluded from the interactive provider list: the
    // remaining eight providers must appear in order and no item may be "mock".
    try std.testing.expectEqual(@as(usize, 8), items.items.len);
    try std.testing.expectEqualStrings("lmstudio", items.items[0].value);
    try std.testing.expectEqualStrings("opencode_zen", items.items[1].value);
    try std.testing.expectEqualStrings("opencode_go", items.items[2].value);
    try std.testing.expectEqualStrings("copilot", items.items[3].value);
    try std.testing.expectEqualStrings("unsloth", items.items[4].value);
    try std.testing.expectEqualStrings("Unsloth", items.items[4].label);
    try std.testing.expectEqualStrings("ollama", items.items[5].value);
    try std.testing.expectEqualStrings("Ollama", items.items[5].label);
    try std.testing.expectEqualStrings("ollama_cloud", items.items[6].value);
    try std.testing.expectEqualStrings("Ollama Cloud", items.items[6].label);
    try std.testing.expectEqualStrings("llama", items.items[7].value);
    try std.testing.expectEqualStrings("llama.cpp", items.items[7].label);
    for (items.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.value, "mock"));
    }
}

test "buildProviderItems hides llama.cpp when the build does not link it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const providers = comptime getDefaultProviders();
    var items = try buildProviderItems(arena, &providers, false);
    defer items.deinit(arena);

    try std.testing.expectEqual(@as(usize, 7), items.items.len);
    for (items.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.value, "llama"));
    }
}
