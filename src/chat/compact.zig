const std = @import("std");
const openai = @import("../providers/openai.zig");
const usage = @import("usage.zig");
const prompts = @import("../prompts/prompts.zig");
const provider = @import("../providers/provider.zig");
const stats = @import("stats.zig");
const accumulator = @import("accumulator.zig");
const chat_retry = @import("retry.zig");
const context_breakdown = @import("context_breakdown.zig");
const utf8 = @import("../core/utf8.zig");

/// Share of the limit a request may reach before it is compacted.
pub const threshold_percent = 80;

/// Tokens of recent conversation an automatic compaction keeps verbatim.
pub fn keepBudget(limit: usize) usize {
    return @intCast(@as(u128, limit) * (100 - threshold_percent) / 100);
}

pub fn shouldCompact(tokens: i64, limit: usize) bool {
    if (tokens <= 0) return false;
    return @as(u128, @intCast(tokens)) * 100 >= @as(u128, limit) * threshold_percent;
}

/// Opens the message that holds a compaction summary. The summary is
/// model-written and may echo tool output, so it travels as a user message
/// rather than with the authority of a system instruction.
const summary_prefix = "Summary of the earlier conversation:\n";

fn isSummary(message: openai.Message) bool {
    return message == .user and std.mem.startsWith(u8, message.user, summary_prefix);
}

/// The half-open range of messages that a compaction replaces with a summary.
pub const Split = struct {
    start: usize,
    end: usize,
};

pub const SplitMode = union(enum) {
    /// Summarize as much as possible (`/compact`).
    forced,
    /// Keep the most recent exchanges that fit this many tokens.
    auto: usize,
};

/// Chooses which messages to summarize. The range starts after the leading
/// system context, so an earlier summary is folded into the next one. It ends
/// where a new exchange begins: at a user message, or at the end of a
/// conversation whose last message is a finished reply. Ending anywhere else
/// could separate an assistant tool call from its results.
pub fn planSplit(messages: []const openai.Message, mode: SplitMode) ?Split {
    var start: usize = 0;
    while (start < messages.len and messages[start] == .system) start += 1;

    var chosen: ?usize = null;
    var end = messages.len;
    while (end > start) : (end -= 1) {
        if (!isExchangeBoundary(messages, end)) continue;
        switch (mode) {
            .forced => return checkedSplit(messages, .{ .start = start, .end = end }),
            .auto => |keep_budget| {
                // The newest exchange is always kept, however large.
                if (end == messages.len) continue;
                const tail = usage.estimateUsage(messages[end..], 0).input_tokens;
                if (chosen == null) chosen = end;
                if (tail <= keep_budget) chosen = end else break;
            },
        }
    }
    const split_end = chosen orelse return null;
    return checkedSplit(messages, .{ .start = start, .end = split_end });
}

/// A split never cuts into the leading system context and always ends where
/// an exchange begins, so no tool call is parted from its results.
fn checkedSplit(messages: []const openai.Message, split: Split) Split {
    std.debug.assert(split.start < split.end);
    std.debug.assert(split.end <= messages.len);
    std.debug.assert(isExchangeBoundary(messages, split.end));
    return split;
}

fn isExchangeBoundary(messages: []const openai.Message, index: usize) bool {
    if (index == messages.len) {
        // Skills and mode prompts can follow a reply; look past them to it.
        var last = index;
        while (last > 0 and messages[last - 1] == .system) last -= 1;
        if (last == 0) return false;
        const reply = messages[last - 1];
        return reply == .assistant and (reply.assistant.tool_calls == null or reply.assistant.tool_calls.?.len == 0);
    }
    return messages[index] == .user;
}

/// Deep-copies `messages` so they survive a reset of the allocator they came from.
pub fn cloneMessages(allocator: std.mem.Allocator, messages: []const openai.Message) ![]openai.Message {
    const copies = try allocator.alloc(openai.Message, messages.len);
    for (messages, copies) |message, *copy| {
        copy.* = switch (message) {
            .system => |text| .{ .system = try allocator.dupe(u8, text) },
            .user => |text| .{ .user = try allocator.dupe(u8, text) },
            .tool => |t| .{ .tool = .{
                .tool_call_id = try allocator.dupe(u8, t.tool_call_id),
                .content = try allocator.dupe(u8, t.content),
            } },
            .assistant => |a| .{ .assistant = .{
                .content = if (a.content) |text| try allocator.dupe(u8, text) else null,
                .tool_calls = if (a.tool_calls) |calls| try cloneToolCalls(allocator, calls) else null,
            } },
        };
    }
    return copies;
}

fn cloneToolCalls(allocator: std.mem.Allocator, calls: []const openai.ToolCall) ![]openai.ToolCall {
    const copies = try allocator.alloc(openai.ToolCall, calls.len);
    for (calls, copies) |call, *copy| {
        copy.* = .{
            .id = try allocator.dupe(u8, call.id),
            .type = try allocator.dupe(u8, call.type),
            .function = .{
                .name = try allocator.dupe(u8, call.function.name),
                .arguments = try allocator.dupe(u8, call.function.arguments),
            },
        };
    }
    return copies;
}

/// Longest tool result copied into the summarizer's transcript.
const max_tool_result_chars = 2000;

/// Builds the request that asks the model to summarize `messages`. The
/// transcript travels as plain text so no tool call has to be paired with a
/// result, and the final instruction stands alone as the last user message.
pub fn buildSummaryRequest(allocator: std.mem.Allocator, messages: []const openai.Message) ![]openai.Message {
    var transcript: std.Io.Writer.Allocating = .init(allocator);
    defer transcript.deinit();
    const w = &transcript.writer;
    for (messages) |message| {
        switch (message) {
            .system => {},
            .user => |text| if (isSummary(message)) {
                try w.print("Earlier summary:\n{s}\n\n", .{text[summary_prefix.len..]});
            } else {
                try w.print("User:\n{s}\n\n", .{text});
            },
            .assistant => |a| {
                if (a.content) |text| try w.print("Assistant:\n{s}\n\n", .{text});
                if (a.tool_calls) |calls| {
                    for (calls) |call| try w.print("Tool call: {s}({s})\n\n", .{ call.function.name, call.function.arguments });
                }
            },
            .tool => |t| {
                if (t.content.len > max_tool_result_chars) {
                    const kept = utf8.prefix(t.content, max_tool_result_chars);
                    try w.print("Tool result:\n{s}\n[truncated]\n\n", .{kept});
                } else {
                    try w.print("Tool result:\n{s}\n\n", .{t.content});
                }
            },
        }
    }

    const request = try allocator.alloc(openai.Message, 3);
    request[0] = .{ .system = prompts.compact };
    request[1] = .{ .user = try transcript.toOwnedSlice() };
    request[2] = .{ .user = "Write the summary now." };
    return request;
}

/// Replaces `messages[split.start..split.end]` with the system messages from
/// that range, kept so skills and mode prompts stay in force, followed by the
/// summary.
pub fn apply(
    allocator: std.mem.Allocator,
    messages: *std.ArrayList(openai.Message),
    split: Split,
    summary: []const u8,
) !void {
    var replacement: std.ArrayList(openai.Message) = .empty;
    defer replacement.deinit(allocator);
    for (messages.items[split.start..split.end]) |message| {
        if (message == .system) try replacement.append(allocator, message);
    }
    const text = try std.mem.concat(allocator, u8, &.{ summary_prefix, summary });
    try replacement.append(allocator, .{ .user = text });
    try messages.replaceRange(allocator, split.start, split.end - split.start, replacement.items);
}

/// What a summary request used: the provider's report, or an estimate from
/// the request and reply text when it sent none.
pub const SummaryUsage = struct {
    usage: ?openai.TurnUsage = null,
    estimated: bool = false,
};

pub const SummaryOutcome = union(enum) {
    ok: []const u8,
    cancelled,
    failed,
};

/// Sends a summarization request built by `buildSummaryRequest`, without
/// tools and without streaming the reply to the terminal. The tokens it uses
/// are still counted in the session statistics, and reported in `usage_out`
/// for the turn that asked for it.
pub fn summarize(
    prov: *provider.Provider,
    allocator: std.mem.Allocator,
    io: std.Io,
    random: std.Random,
    stdout_writer: *std.Io.Writer,
    session_stats: *stats.SessionStats,
    model_key: []const u8,
    request: []const openai.Message,
    usage_out: *SummaryUsage,
) !SummaryOutcome {
    try session_stats.beginTurn(model_key, usage.estimateUsage(request, 0).input_tokens);
    var acc = accumulator.OpenAiAccumulator.init(allocator, io, null, session_stats);
    defer acc.deinit();

    const outcome = try chat_retry.runChatWithRetry(prov, allocator, .{
        .model = model_key,
        .messages = request,
        .tools = &.{},
        .stream = true,
    }, acc.streamCallback(), io, random, stdout_writer);
    // Attach the summarizer's own decode window before the single
    // `finalizeTurn` call: it records the request in the rate accumulator, and
    // a second record would count this request twice, doubling its weight in
    // the token-weighted average and leaving `rate.tokens`/`rate.seconds`
    // meaning something other than their names.
    const measured = acc.decodeSeconds();
    const usage_with_window: ?openai.TurnUsage = if (acc.usage) |reported| timed: {
        var timed_usage = reported;
        if (timed_usage.decode_seconds == null) timed_usage.decode_seconds = measured;
        break :timed timed_usage;
    } else timed: {
        var estimated = usage.estimateUsage(request, acc.estimatedOutputChars());
        estimated.decode_seconds = measured;
        break :timed estimated;
    };
    session_stats.finalizeTurn(usage_with_window, .{ .estimated = acc.usage == null });
    usage_out.* = .{
        .usage = usage_with_window,
        .estimated = acc.usage == null,
    };

    return switch (outcome) {
        .cancelled => .cancelled,
        .failed => .failed,
        .success => if (std.mem.trim(u8, acc.content.items, &std.ascii.whitespace).len == 0)
            .failed
        else
            .{ .ok = try allocator.dupe(u8, acc.content.items) },
    };
}

pub const ContextArgument = union(enum) {
    show,
    set: usize,
    off,
    tier: ContextTier,
    invalid,
};

/// Parses the argument of `/context [tokens|off|default|long]`.
pub fn parseContextArgument(text: ?[]const u8) ContextArgument {
    const trimmed = std.mem.trim(u8, text orelse "", &std.ascii.whitespace);
    if (trimmed.len == 0) return .show;
    if (std.ascii.eqlIgnoreCase(trimmed, "off")) return .off;
    if (ContextTier.parse(trimmed)) |tier| return .{ .tier = tier };
    const tokens = std.fmt.parseInt(usize, trimmed, 10) catch return .invalid;
    if (tokens == 0) return .invalid;
    return .{ .set = tokens };
}

const ProviderKind = std.meta.Tag(provider.Provider);
pub const ContextTier = provider.ContextTier;

/// Tracks how large the conversation may grow before it is compacted.
pub const ContextBudget = struct {
    const remembered_capacity = 16;
    const RememberedWindow = struct { key_hash: u64, prompt: ?usize, window: ?usize };

    /// Budget set by `/context`, `--max-context`, or `max_context_tokens`.
    explicit: ?usize = null,
    /// The explicit budget the session started with, restored for a new conversation.
    startup_explicit: ?usize = null,
    /// Set by `/context off`: no limit, whatever the model reports.
    disabled: bool = false,
    /// Which window to budget for models priced in context tiers.
    tier: ContextTier = .default,
    /// The tier the session started with, restored for a new conversation.
    startup_tier: ContextTier = .default,
    /// Context window the provider reports for the active model, if any.
    model_reported: ?usize = null,
    /// Whole window (prompt and reply) of the active model, shown to the user.
    model_window: ?usize = null,
    /// Hash of the provider and model key `model_reported` was looked up for,
    /// so switching either one triggers a new lookup.
    model_reported_key_hash: ?u64 = null,
    /// Windows already looked up this session, so switching back to a model
    /// does not ask the provider again (for OpenCode, a catalog download).
    remembered: [remembered_capacity]RememberedWindow = undefined,
    remembered_len: usize = 0,
    remembered_next: usize = 0,
    /// Input tokens the provider reported for the most recent request, and
    /// how many messages that request carried.
    last_prompt_tokens: ?i64 = null,
    last_prompt_message_count: usize = 0,

    /// Budget from `--max-context` or, failing that, `max_context_tokens`.
    pub fn init(cli_limit: ?usize, config_limit: ?u64) ContextBudget {
        const configured: ?usize = if (config_limit) |value| std.math.cast(usize, value) else null;
        const chosen = cli_limit orelse configured;
        const explicit = if (chosen == 0) null else chosen;
        return .{ .explicit = explicit, .startup_explicit = explicit };
    }

    /// Drops `/context` changes and recorded usage when the conversation is
    /// replaced by `/new` or `/resume`.
    pub fn resetConversation(self: *ContextBudget) void {
        self.explicit = self.startup_explicit;
        self.disabled = false;
        self.tier = self.startup_tier;
        self.resetUsage();
    }

    /// The effective token limit, or null when auto compaction is off.
    pub fn limit(self: *const ContextBudget) ?usize {
        if (self.disabled) return null;
        return self.explicit orelse self.model_reported;
    }

    /// The model's whole window, shown alongside the limit. Null when a token
    /// limit replaces the model's own, or when the provider does not say.
    pub fn window(self: *const ContextBudget) ?usize {
        if (self.disabled or self.explicit != null) return null;
        return self.model_window;
    }

    /// True when the limit depends on a model window not yet looked up.
    pub fn needsModelLookup(self: *const ContextBudget, provider_kind: ProviderKind, model_key: []const u8) bool {
        if (self.explicit != null or self.disabled) return false;
        const key_hash = self.modelKeyHash(provider_kind, model_key);
        return self.model_reported_key_hash != key_hash and self.recall(key_hash) == null;
    }

    pub fn setExplicit(self: *ContextBudget, tokens: usize) void {
        self.explicit = tokens;
        self.disabled = false;
    }

    /// Sets the tier the session starts with, from `--context-tier` or config.
    pub fn setStartupTier(self: *ContextBudget, tier: ContextTier) void {
        self.tier = tier;
        self.startup_tier = tier;
    }

    /// Budgets by the model's window in `tier`, replacing any token limit.
    pub fn setTier(self: *ContextBudget, tier: ContextTier) void {
        self.tier = tier;
        self.explicit = null;
        self.disabled = false;
    }

    pub fn disable(self: *ContextBudget) void {
        self.explicit = null;
        self.disabled = true;
    }

    /// The context limit for `model_key`. Without an explicit budget, the
    /// provider is asked once per model. A model the provider reports no
    /// window for leaves auto compaction off; a lookup that got no answer
    /// is retried on the next request.
    pub fn resolveLimit(self: *ContextBudget, prov: *provider.Provider, model_key: []const u8) ?usize {
        if (self.explicit != null or self.disabled) return self.limit();
        const provider_kind = std.meta.activeTag(prov.*);
        const key_hash = self.modelKeyHash(provider_kind, model_key);
        if (self.model_reported_key_hash != key_hash) {
            if (self.recall(key_hash)) |known| {
                self.model_reported = known.prompt;
                self.model_window = known.window;
                self.model_reported_key_hash = key_hash;
            } else {
                self.setModelReported(provider_kind, model_key, prov.contextLength(model_key, self.tier));
            }
        }
        return self.limit();
    }

    /// Records what a model list already said about `model_key` in each tier,
    /// e.g. while selecting a model, so neither tier is looked up again.
    pub fn rememberModel(self: *ContextBudget, provider_kind: ProviderKind, model_key: []const u8, default: provider.ContextLookup, long_context: provider.ContextLookup) void {
        inline for (.{ .{ ContextTier.default, default }, .{ ContextTier.long_context, long_context } }) |entry| {
            switch (entry[1]) {
                .size => |size| self.remember(keyHashFor(provider_kind, model_key, entry[0]), size.prompt, size.window),
                .unreported => self.remember(keyHashFor(provider_kind, model_key, entry[0]), null, null),
                .not_loaded => {},
            }
        }
    }

    /// Records a lookup's answer. A model that is not loaded yet is looked
    /// up again on the next request rather than remembered as unreported.
    pub fn setModelReported(self: *ContextBudget, provider_kind: ProviderKind, model_key: []const u8, lookup: provider.ContextLookup) void {
        self.model_reported = switch (lookup) {
            .size => |size| size.prompt,
            .unreported, .not_loaded => null,
        };
        self.model_window = switch (lookup) {
            .size => |size| size.window,
            .unreported, .not_loaded => null,
        };
        self.model_reported_key_hash = switch (lookup) {
            .not_loaded => null,
            .size, .unreported => self.modelKeyHash(provider_kind, model_key),
        };
        if (self.model_reported_key_hash) |key_hash| self.remember(key_hash, self.model_reported, self.model_window);
    }

    fn recall(self: *const ContextBudget, key_hash: u64) ?RememberedWindow {
        for (self.remembered[0..self.remembered_len]) |known| {
            if (known.key_hash == key_hash) return known;
        }
        return null;
    }

    fn remember(self: *ContextBudget, key_hash: u64, prompt: ?usize, shown: ?usize) void {
        for (self.remembered[0..self.remembered_len]) |*known| {
            if (known.key_hash == key_hash) {
                known.prompt = prompt;
                known.window = shown;
                return;
            }
        }
        self.remembered[self.remembered_next] = .{ .key_hash = key_hash, .prompt = prompt, .window = shown };
        self.remembered_next = (self.remembered_next + 1) % remembered_capacity;
        self.remembered_len = @min(self.remembered_len + 1, remembered_capacity);
    }

    /// Identifies a lookup by provider, model, and tier, since a tier
    /// changes the window a model reports.
    fn modelKeyHash(self: *const ContextBudget, provider_kind: ProviderKind, model_key: []const u8) u64 {
        return keyHashFor(provider_kind, model_key, self.tier);
    }

    fn keyHashFor(provider_kind: ProviderKind, model_key: []const u8, tier: ContextTier) u64 {
        const seed = @as(u64, @backingInt(provider_kind)) << 8 | @backingInt(tier);
        return std.hash.Wyhash.hash(seed, model_key);
    }

    /// Records the provider-reported size of a request of `message_count` messages.
    pub fn recordPrompt(self: *ContextBudget, input_tokens: i64, message_count: usize) void {
        self.last_prompt_tokens = input_tokens;
        self.last_prompt_message_count = message_count;
    }

    /// Records a finished request's usage, skipping usage that was only
    /// estimated because the provider reported none.
    pub fn recordTurn(self: *ContextBudget, turn_usage: ?openai.TurnUsage, estimated: bool, message_count: usize) void {
        if (estimated) return;
        const reported = turn_usage orelse return;
        self.recordPrompt(reported.input_tokens, message_count);
    }

    pub fn resetUsage(self: *ContextBudget) void {
        self.last_prompt_tokens = null;
        self.last_prompt_message_count = 0;
    }

    /// Approximate tokens the next request will carry, tool definitions
    /// included. Starts from the last provider-reported prompt size when it
    /// still describes a prefix of the conversation, and estimates only the
    /// messages added since. Never less than the character estimate, in case a
    /// provider under-reports.
    pub fn estimate(self: *const ContextBudget, messages: []const openai.Message, tools: []const openai.ToolDefinition) i64 {
        const by_characters = context_breakdown.measure(messages, tools).total();
        if (self.last_prompt_tokens) |reported| {
            if (self.last_prompt_message_count <= messages.len) {
                const newer = usage.estimateUsage(messages[self.last_prompt_message_count..], 0).input_tokens;
                return @max(reported + newer, by_characters);
            }
        }
        return by_characters;
    }
};

test "limit prefers the explicit budget over the model's reported window" {
    const budget = ContextBudget{ .explicit = 32000, .model_reported = 128000 };
    try std.testing.expectEqual(@as(?usize, 32000), budget.limit());
}

test "limit falls back to the model's reported window" {
    const budget = ContextBudget{ .model_reported = 128000 };
    try std.testing.expectEqual(@as(?usize, 128000), budget.limit());
}

test "limit is null when nothing is known" {
    const budget = ContextBudget{};
    try std.testing.expectEqual(@as(?usize, null), budget.limit());
}

test "estimate uses the character estimate before any provider usage is known" {
    const budget = ContextBudget{};
    const messages = [_]openai.Message{
        .{ .system = "12345678" },
        .{ .user = "abcdefgh" },
    };
    try std.testing.expectEqual(@as(i64, 4), budget.estimate(&messages, &.{}));
}

test "estimate adds newer messages to the last reported prompt size" {
    var budget = ContextBudget{};
    const messages = [_]openai.Message{
        .{ .system = "12345678" },
        .{ .user = "abcdefgh" },
        .{ .assistant = .{ .content = "0123456789abcdef" } },
    };
    budget.recordPrompt(1000, 2);
    try std.testing.expectEqual(@as(i64, 1004), budget.estimate(&messages, &.{}));
}

test "estimate ignores reported usage once the conversation shrank" {
    var budget = ContextBudget{};
    budget.recordPrompt(1000, 5);
    const messages = [_]openai.Message{.{ .user = "abcdefgh" }};
    try std.testing.expectEqual(@as(i64, 2), budget.estimate(&messages, &.{}));
}

test "resetUsage forgets the reported prompt size" {
    var budget = ContextBudget{};
    budget.recordPrompt(1000, 1);
    budget.resetUsage();
    const messages = [_]openai.Message{.{ .user = "abcdefgh" }};
    try std.testing.expectEqual(@as(i64, 2), budget.estimate(&messages, &.{}));
}

test "shouldCompact triggers at 80 percent of the limit" {
    try std.testing.expect(!shouldCompact(799, 1000));
    try std.testing.expect(shouldCompact(800, 1000));
    try std.testing.expect(shouldCompact(1500, 1000));
}

const long_text = &@as([400]u8, @splat('x')); // 100 estimated tokens

test "planSplit forced summarizes every exchange between turns" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = "hello" },
        .{ .assistant = .{ .content = "hi" } },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 3 }, planSplit(&messages, .forced).?);
}

test "planSplit has nothing to summarize without a conversation" {
    const messages = [_]openai.Message{.{ .system = "system prompt" }};
    try std.testing.expectEqual(@as(?Split, null), planSplit(&messages, .forced));
}

test "planSplit auto keeps the recent exchanges that fit the keep budget" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = long_text },
        .{ .assistant = .{ .content = long_text } },
        .{ .user = "short question" },
        .{ .assistant = .{ .content = "short answer" } },
        .{ .user = "next question" },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 3 }, planSplit(&messages, .{ .auto = 50 }).?);
}

test "planSplit auto never separates a tool call from its result" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = long_text },
        .{ .assistant = .{ .content = long_text } },
        .{ .user = "read it" },
        .{ .assistant = .{ .tool_calls = &.{
            .{ .id = "call_1", .function = .{ .name = "read_file", .arguments = "{}" } },
        } } },
        .{ .tool = .{ .tool_call_id = "call_1", .content = long_text } },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 3 }, planSplit(&messages, .{ .auto = 10 }).?);
}

test "planSplit auto cannot summarize the only pending request" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = long_text },
    };
    try std.testing.expectEqual(@as(?Split, null), planSplit(&messages, .{ .auto = 10 }));
}

test "buildSummaryRequest renders the transcript for the summarizer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const messages = [_]openai.Message{
        .{ .user = "hello" },
        .{ .assistant = .{ .content = "let me look", .tool_calls = &.{
            .{ .id = "call_1", .function = .{ .name = "read_file", .arguments = "{\"path\":\"a.zig\"}" } },
        } } },
        .{ .tool = .{ .tool_call_id = "call_1", .content = "const a = 1;" } },
        .{ .assistant = .{ .content = "done" } },
    };

    const request = try buildSummaryRequest(arena_state.allocator(), &messages);

    try std.testing.expectEqual(@as(usize, 3), request.len);
    try std.testing.expectEqualStrings(prompts.compact, request[0].system);
    try std.testing.expectEqualStrings(
        "User:\nhello\n\nAssistant:\nlet me look\n\nTool call: read_file({\"path\":\"a.zig\"})\n\nTool result:\nconst a = 1;\n\nAssistant:\ndone\n\n",
        request[1].user,
    );
    try std.testing.expectEqualStrings("Write the summary now.", request[2].user);
}

test "buildSummaryRequest truncates long tool results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const messages = [_]openai.Message{
        .{ .tool = .{ .tool_call_id = "call_1", .content = &@as([3000]u8, @splat('y')) } },
    };

    const request = try buildSummaryRequest(arena_state.allocator(), &messages);

    const expected = "Tool result:\n" ++ &@as([2000]u8, @splat('y')) ++ "\n[truncated]\n\n";
    try std.testing.expectEqualStrings(expected, request[1].user);
}

test "buildSummaryRequest truncates tool results on a character boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const messages = [_]openai.Message{
        .{ .tool = .{ .tool_call_id = "call_1", .content = &@as([1999]u8, @splat('y')) ++ "é" ++ &@as([100]u8, @splat('z')) } },
    };

    const request = try buildSummaryRequest(arena_state.allocator(), &messages);

    const expected = "Tool result:\n" ++ &@as([1999]u8, @splat('y')) ++ "\n[truncated]\n\n";
    try std.testing.expectEqualStrings(expected, request[1].user);
}

test "apply replaces the range with its system messages and a user-role summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(openai.Message) = .empty;
    try messages.appendSlice(arena, &.{
        .{ .system = "base prompt" },
        .{ .user = "first question" },
        .{ .system = "skill content" },
        .{ .assistant = .{ .content = "first answer" } },
        .{ .user = "second question" },
    });

    try apply(arena, &messages, .{ .start = 1, .end = 4 }, "they asked a question");

    const expected = [_]openai.Message{
        .{ .system = "base prompt" },
        .{ .system = "skill content" },
        .{ .user = "Summary of the earlier conversation:\nthey asked a question" },
        .{ .user = "second question" },
    };
    try std.testing.expectEqualDeep(@as([]const openai.Message, &expected), messages.items);
}

fn runSummarizeForTest(arena: std.mem.Allocator, request: []const openai.Message) !SummaryOutcome {
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();
    var output = std.Io.Writer.Allocating.init(arena);
    var session_stats = stats.SessionStats.init(arena, std.testing.io);
    var random_source: std.Random.IoSource = .{ .io = std.testing.io };
    var summary_usage: SummaryUsage = .{};
    return summarize(
        &prov,
        arena,
        std.testing.io,
        random_source.interface(),
        &output.writer,
        &session_stats,
        "mock-model",
        request,
        &summary_usage,
    );
}

test "summarize returns the model's reply without streaming it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const request = [_]openai.Message{ .{ .system = prompts.compact }, .{ .user = "Write the summary now, fast." } };

    const outcome = try runSummarizeForTest(arena_state.allocator(), &request);

    try std.testing.expect(std.mem.indexOf(u8, outcome.ok, "You said: Write the summary now, fast.") != null);
}

test "summarize fails on an empty reply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const request = [_]openai.Message{.{ .user = "empty" }};

    const outcome = try runSummarizeForTest(arena_state.allocator(), &request);

    try std.testing.expect(outcome == .failed);
}

test "summarize records the summary in the rate exactly once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();
    var output = std.Io.Writer.Allocating.init(arena);
    var session_stats = stats.SessionStats.init(arena, std.testing.io);
    var random_source: std.Random.IoSource = .{ .io = std.testing.io };
    var summary_usage: SummaryUsage = .{};

    // The mock reports no `tokens_per_second`, so only the measured window can
    // supply the seconds. Without it the summary is excluded from every rate.
    const request = [_]openai.Message{ .{ .system = prompts.compact }, .{ .user = "say slow" } };
    const outcome = try summarize(
        &prov,
        arena,
        std.testing.io,
        random_source.interface(),
        &output.writer,
        &session_stats,
        "mock-model",
        &request,
        &summary_usage,
    );
    try std.testing.expect(outcome == .ok);

    // The mock reports no usage, so the token count is estimated. The measured
    // window still supplies real seconds, which is the case that matters: an
    // estimated summary with no window would be excluded from every rate.
    try std.testing.expect(summary_usage.estimated);
    try std.testing.expect(summary_usage.usage.?.decode_seconds != null);

    // Recorded once, so the accumulator's tokens are exactly the usage it
    // reports. Recording it twice would double its weight in the average.
    const rate = session_stats.models.items[0].stats.rate;
    try std.testing.expect(rate.tokens > 0);
    try std.testing.expectEqual(summary_usage.usage.?.output_tokens, rate.tokens);
    try std.testing.expect(rate.estimated);
}

test "init prefers the command-line budget over the config file" {
    const budget = ContextBudget.init(16000, 64000);
    try std.testing.expectEqual(@as(?usize, 16000), budget.limit());
}

test "init falls back to the config file budget" {
    const budget = ContextBudget.init(null, 64000);
    try std.testing.expectEqual(@as(?usize, 64000), budget.limit());
}

test "init leaves the budget to the model when neither is set" {
    const budget = ContextBudget.init(null, null);
    try std.testing.expectEqual(@as(?usize, null), budget.limit());
}

test "recordTurn keeps provider-reported usage" {
    var budget = ContextBudget{};
    budget.recordTurn(.{ .input_tokens = 500, .output_tokens = 20 }, false, 1);
    const messages = [_]openai.Message{ .{ .user = "abcdefgh" }, .{ .user = "abcdefgh" } };
    try std.testing.expectEqual(@as(i64, 502), budget.estimate(&messages, &.{}));
}

test "recordTurn ignores estimated usage" {
    var budget = ContextBudget{};
    budget.recordTurn(.{ .input_tokens = 500, .output_tokens = 20 }, true, 1);
    budget.recordTurn(null, false, 1);
    const messages = [_]openai.Message{ .{ .user = "abcdefgh" }, .{ .user = "abcdefgh" } };
    try std.testing.expectEqual(@as(i64, 4), budget.estimate(&messages, &.{}));
}

test "estimate never drops below the character estimate when usage is under-reported" {
    var budget = ContextBudget{};
    budget.recordPrompt(1, 1);
    const messages = [_]openai.Message{ .{ .user = long_text }, .{ .user = "abcdefgh" } };
    try std.testing.expectEqual(@as(i64, 102), budget.estimate(&messages, &.{}));
}

test "needsModelLookup asks once per model and never with an explicit budget" {
    var budget = ContextBudget{};
    try std.testing.expect(budget.needsModelLookup(.lmstudio, "model-a"));
    budget.setModelReported(.lmstudio, "model-a", .unreported);
    try std.testing.expect(!budget.needsModelLookup(.lmstudio, "model-a"));
    try std.testing.expect(budget.needsModelLookup(.lmstudio, "model-b"));

    const explicit = ContextBudget{ .explicit = 1000 };
    try std.testing.expect(!explicit.needsModelLookup(.lmstudio, "model-a"));
}

test "needsModelLookup asks again after switching provider with the same model id" {
    var budget = ContextBudget{};
    budget.setModelReported(.lmstudio, "shared-model", .{ .size = .{ .prompt = 32768 } });
    try std.testing.expect(budget.needsModelLookup(.copilot, "shared-model"));
}

test "choosing a context tier looks the model up again and remembers both tiers" {
    var budget = ContextBudget{};
    budget.setModelReported(.copilot, "gpt-6-luna", .{ .size = .{ .prompt = 272000 } });

    budget.setTier(.long_context);
    try std.testing.expect(budget.needsModelLookup(.copilot, "gpt-6-luna"));
    budget.setModelReported(.copilot, "gpt-6-luna", .{ .size = .{ .prompt = 872000 } });
    try std.testing.expectEqual(@as(?usize, 872000), budget.limit());

    budget.setTier(.default);
    try std.testing.expect(!budget.needsModelLookup(.copilot, "gpt-6-luna"));
}

test "choosing a context tier replaces a token limit and a new conversation restores the startup tier" {
    var budget = ContextBudget.init(64000, null);
    budget.setStartupTier(.long_context);
    budget.setExplicit(32000);

    budget.setTier(.default);
    try std.testing.expectEqual(@as(?usize, null), budget.explicit);
    try std.testing.expectEqual(ContextTier.default, budget.tier);

    budget.resetConversation();
    try std.testing.expectEqual(ContextTier.long_context, budget.tier);
    try std.testing.expectEqual(@as(?usize, 64000), budget.explicit);
}

test "window shows the model's whole window while compaction uses its prompt limit" {
    var budget = ContextBudget{};
    budget.setModelReported(.copilot, "gpt-6-luna", .{ .size = .{ .prompt = 272000, .window = 400000 } });
    try std.testing.expectEqual(@as(?usize, 272000), budget.limit());
    try std.testing.expectEqual(@as(?usize, 400000), budget.window());

    budget.setExplicit(64000);
    try std.testing.expectEqual(@as(?usize, null), budget.window());
}

test "resolveLimit recalls a model's window along with its limit" {
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    var budget = ContextBudget{};
    budget.setModelReported(.mock, "mock-model", .{ .size = .{ .prompt = 5000, .window = 9000 } });
    budget.setModelReported(.mock, "mock-model-fast", .{ .size = .{ .prompt = 1000 } });
    try std.testing.expectEqual(@as(?usize, null), budget.window());

    try std.testing.expectEqual(@as(?usize, 5000), budget.resolveLimit(&prov, "mock-model"));
    try std.testing.expectEqual(@as(?usize, 9000), budget.window());
}

test "rememberModel records both tiers so neither is looked up again" {
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    var budget = ContextBudget{};
    budget.rememberModel(.mock, "mock-model", .{ .size = .{ .prompt = 272000, .window = 400000 } }, .{ .size = .{ .prompt = 872000, .window = 1000000 } });

    // A fresh lookup would report the mock's own 128000.
    try std.testing.expectEqual(@as(?usize, 272000), budget.resolveLimit(&prov, "mock-model"));
    try std.testing.expectEqual(@as(?usize, 400000), budget.window());
    budget.setTier(.long_context);
    try std.testing.expectEqual(@as(?usize, 872000), budget.resolveLimit(&prov, "mock-model"));
    try std.testing.expectEqual(@as(?usize, 1000000), budget.window());
}

test "setStartupTier keeps a token limit and an off switch, and survives a new conversation" {
    var limited = ContextBudget.init(64000, null);
    limited.setStartupTier(.long_context);
    try std.testing.expectEqual(@as(?usize, 64000), limited.explicit);
    limited.resetConversation();
    try std.testing.expectEqual(ContextTier.long_context, limited.tier);

    var off = ContextBudget{};
    off.disable();
    off.setStartupTier(.long_context);
    try std.testing.expect(off.disabled);
}

test "needsModelLookup asks again while the model is not loaded yet" {
    var budget = ContextBudget{};
    budget.setModelReported(.ollama, "qwen3:8b", .not_loaded);
    try std.testing.expect(budget.needsModelLookup(.ollama, "qwen3:8b"));
    try std.testing.expectEqual(@as(?usize, null), budget.limit());

    budget.setModelReported(.ollama, "qwen3:8b", .{ .size = .{ .prompt = 32768 } });
    try std.testing.expect(!budget.needsModelLookup(.ollama, "qwen3:8b"));
    try std.testing.expectEqual(@as(?usize, 32768), budget.limit());
}

test "a second compaction folds the earlier summary into the new one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(openai.Message) = .empty;
    try messages.appendSlice(arena, &.{
        .{ .system = "base prompt" },
        .{ .user = "first question" },
        .{ .assistant = .{ .content = "first answer" } },
    });
    try apply(arena, &messages, planSplit(messages.items, .forced).?, "earlier summary");
    try messages.appendSlice(arena, &.{
        .{ .user = "second question" },
        .{ .assistant = .{ .content = "second answer" } },
    });

    const split = planSplit(messages.items, .forced).?;
    try std.testing.expectEqual(Split{ .start = 1, .end = 4 }, split);

    const request = try buildSummaryRequest(arena, messages.items[split.start..split.end]);
    try std.testing.expectEqualStrings(
        "Earlier summary:\nearlier summary\n\nUser:\nsecond question\n\nAssistant:\nsecond answer\n\n",
        request[1].user,
    );

    try apply(arena, &messages, split, "combined summary");
    const expected = [_]openai.Message{
        .{ .system = "base prompt" },
        .{ .user = "Summary of the earlier conversation:\ncombined summary" },
    };
    try std.testing.expectEqualDeep(@as([]const openai.Message, &expected), messages.items);
}

test "resolveLimit looks up the model's window from the provider" {
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    var budget = ContextBudget{};
    try std.testing.expectEqual(@as(?usize, 128000), budget.resolveLimit(&prov, "mock-model"));
    try std.testing.expectEqual(@as(?usize, null), budget.resolveLimit(&prov, "not-a-mock-model"));
}

test "resolveLimit remembers each model's window when switching back to it" {
    const mock = @import("../providers/mock.zig");
    var prov = provider.Provider{ .mock = mock.MockClient.init(std.testing.allocator, std.testing.io) };
    defer prov.deinit();

    var budget = ContextBudget{};
    // A remembered window differs from what a fresh lookup (128000) would say.
    budget.setModelReported(.mock, "mock-model", .{ .size = .{ .prompt = 5000 } });
    try std.testing.expectEqual(@as(?usize, 32000), budget.resolveLimit(&prov, "mock-model-fast"));
    try std.testing.expect(!budget.needsModelLookup(.mock, "mock-model"));
    try std.testing.expectEqual(@as(?usize, 5000), budget.resolveLimit(&prov, "mock-model"));
}

test "parseContextArgument reads a limit, off, or nothing" {
    try std.testing.expectEqual(ContextArgument.show, parseContextArgument(null));
    try std.testing.expectEqual(ContextArgument.show, parseContextArgument("  "));
    try std.testing.expectEqual(ContextArgument{ .set = 64000 }, parseContextArgument(" 64000 "));
    try std.testing.expectEqual(ContextArgument.off, parseContextArgument("OFF"));
    try std.testing.expectEqual(ContextArgument.invalid, parseContextArgument("0"));
    try std.testing.expectEqual(ContextArgument.invalid, parseContextArgument("lots"));
}

test "parseContextArgument reads a context tier" {
    try std.testing.expectEqual(ContextArgument{ .tier = .long_context }, parseContextArgument("long"));
    try std.testing.expectEqual(ContextArgument{ .tier = .default }, parseContextArgument(" default "));
}

test "disable turns auto compaction off even when the model reports a window" {
    var budget = ContextBudget{ .model_reported = 128000 };
    budget.disable();
    try std.testing.expectEqual(@as(?usize, null), budget.limit());
    try std.testing.expect(!budget.needsModelLookup(.lmstudio, "model-a"));

    budget.setExplicit(4000);
    try std.testing.expectEqual(@as(?usize, 4000), budget.limit());
}

test "resetConversation restores the startup budget and forgets usage" {
    var budget = ContextBudget.init(16000, null);
    budget.disable();
    budget.recordPrompt(9000, 1);

    budget.resetConversation();

    try std.testing.expectEqual(@as(?usize, 16000), budget.limit());
    const messages = [_]openai.Message{.{ .user = "abcdefgh" }};
    try std.testing.expectEqual(@as(i64, 2), budget.estimate(&messages, &.{}));
}

test "init ignores a zero budget" {
    const budget = ContextBudget.init(null, 0);
    try std.testing.expectEqual(@as(?usize, null), budget.limit());
}

test "keepBudget is the share of the limit left under the threshold" {
    try std.testing.expectEqual(@as(usize, 200), keepBudget(1000));
    try std.testing.expectEqual(std.math.maxInt(usize) / 5, keepBudget(std.math.maxInt(usize)));
}

test "planSplit auto keeps an oversized newest exchange of a finished conversation" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = "earlier question" },
        .{ .assistant = .{ .content = "earlier answer" } },
        .{ .user = long_text },
        .{ .assistant = .{ .content = long_text } },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 3 }, planSplit(&messages, .{ .auto = 10 }).?);
}

test "planSplit auto has nothing to summarize when only the newest exchange exists" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = long_text },
        .{ .assistant = .{ .content = long_text } },
    };
    try std.testing.expectEqual(@as(?Split, null), planSplit(&messages, .{ .auto = 10 }));
}

test "cloneMessages deep-copies every message into the new allocator" {
    var source_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    const source = source_state.allocator();
    const original = [_]openai.Message{
        .{ .system = try source.dupe(u8, "system prompt") },
        .{ .user = try source.dupe(u8, "read it") },
        .{ .assistant = .{ .content = try source.dupe(u8, "looking"), .tool_calls = try source.dupe(openai.ToolCall, &.{
            .{ .id = try source.dupe(u8, "call_1"), .function = .{ .name = try source.dupe(u8, "read_file"), .arguments = try source.dupe(u8, "{}") } },
        }) } },
        .{ .tool = .{ .tool_call_id = try source.dupe(u8, "call_1"), .content = try source.dupe(u8, "contents") } },
        .{ .assistant = .{} },
    };

    var target_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer target_state.deinit();
    const cloned = try cloneMessages(target_state.allocator(), &original);

    const expected = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = "read it" },
        .{ .assistant = .{ .content = "looking", .tool_calls = &.{
            .{ .id = "call_1", .function = .{ .name = "read_file", .arguments = "{}" } },
        } } },
        .{ .tool = .{ .tool_call_id = "call_1", .content = "contents" } },
        .{ .assistant = .{} },
    };
    // Freeing the source proves nothing in the copy still points into it.
    source_state.deinit();
    try std.testing.expectEqualDeep(@as([]const openai.Message, &expected), cloned);
}

test "planSplit forced looks past trailing system messages to a finished reply" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = "hello" },
        .{ .assistant = .{ .content = "hi" } },
        .{ .system = "planning prompt" },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 4 }, planSplit(&messages, .forced).?);
}

test "planSplit forced keeps a pending tool call even behind a system message" {
    const messages = [_]openai.Message{
        .{ .system = "system prompt" },
        .{ .user = "hello" },
        .{ .assistant = .{ .content = "hi" } },
        .{ .user = "read it" },
        .{ .assistant = .{ .tool_calls = &.{
            .{ .id = "call_1", .function = .{ .name = "read_file", .arguments = "{}" } },
        } } },
        .{ .tool = .{ .tool_call_id = "call_1", .content = "contents" } },
        .{ .system = "skill content" },
    };
    try std.testing.expectEqual(Split{ .start = 1, .end = 3 }, planSplit(&messages, .forced).?);
}

test "estimate counts tool definitions before any provider usage is known" {
    var function: std.json.ObjectMap = .empty;
    defer function.deinit(std.testing.allocator);
    try function.put(std.testing.allocator, "name", .{ .string = "read_file" });
    const tools = [_]openai.ToolDefinition{.{ .function = .{ .object = function } }};
    const budget = ContextBudget{};
    const messages = [_]openai.Message{.{ .user = "abcdefgh" }};
    // 2 tokens of messages and 12 of the 51-character tool definition.
    try std.testing.expectEqual(@as(i64, 14), budget.estimate(&messages, &tools));
}

test "estimate matches the sum of the context breakdown" {
    const budget = ContextBudget{};
    const messages = [_]openai.Message{
        .{ .system = "1234567" },
        .{ .user = "abcdefg" },
    };
    // /context lists 1 token of system prompt and 1 of messages.
    try std.testing.expectEqual(@as(i64, 2), budget.estimate(&messages, &.{}));
}
