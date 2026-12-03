const std = @import("std");
const ansi = @import("../tui/ansi.zig");
const memory = @import("../core/memory.zig");
const pricing = @import("../providers/pricing.zig");
const token_stats = @import("../tui/token_stats.zig");
const openai = @import("../providers/openai.zig");

/// Output-token throughput, weighted by tokens rather than by request.
///
/// Rates are summed as `tokens / seconds` pairs so one long answer outweighs a
/// two-token tool call, which a plain mean of per-request rates would not do.
/// The provider's own `tokens_per_second` wins when it reports one, because it
/// times generation server-side; otherwise the locally measured decode window
/// is used. A request that produced no output, or whose seconds are unknown or
/// non-positive, is left out instead of being counted as zero.
pub const RateAccumulator = struct {
    /// Output tokens summed over the countable requests.
    tokens: i64 = 0,
    /// Decode seconds summed over the same requests.
    seconds: f64 = 0,
    /// Output tokens across every request that produced any, countable or not.
    /// Compared with `tokens` it says how much of the model's output the rate
    /// actually covers, which `tokens`/`seconds` alone cannot: a rate built
    /// from one of three requests looks exactly like a complete one.
    seen_tokens: i64 = 0,
    /// Whether some counted request contributed an estimated token count rather
    /// than a provider-reported one. The rate is a ratio of that numerator to a
    /// real clock reading, so once mixed the figure can never be separated
    /// again; the marker has to be carried from the start.
    estimated: bool = false,

    pub fn add(self: *@This(), usage: openai.TurnUsage, estimated: bool) void {
        const tokens = usage.output_tokens;
        if (tokens <= 0) return;
        self.seen_tokens += tokens;

        const seconds = decodeSecondsFor(usage) orelse return;
        if (!std.math.isFinite(seconds) or seconds <= 0) return;

        self.tokens += tokens;
        self.seconds += seconds;
        self.estimated = self.estimated or estimated;
    }

    /// Whether the rate covers every request that produced output. When it does
    /// not, the figure describes only part of the output and the caller must
    /// say so rather than presenting it as the model's speed.
    pub fn coversAllOutput(self: *const @This()) bool {
        return self.tokens >= self.seen_tokens;
    }

    /// The weighted rate, or null when nothing countable was added.
    pub fn tokensPerSecond(self: *const @This()) ?f64 {
        if (self.tokens <= 0) return null;
        if (!std.math.isFinite(self.seconds) or self.seconds <= 0) return null;
        return @as(f64, @floatFromInt(self.tokens)) / self.seconds;
    }
};

/// How long the request spent decoding its output. A provider-reported rate
/// implies the seconds it took, which is what lets both sources feed the same
/// accumulator.
fn decodeSecondsFor(usage: openai.TurnUsage) ?f64 {
    if (usage.tokens_per_second) |rate| {
        if (std.math.isFinite(rate) and rate > 0) {
            return @as(f64, @floatFromInt(usage.output_tokens)) / rate;
        }
    }
    return usage.decode_seconds;
}

pub const PerModelStats = struct {
    turn_count: usize = 0,
    /// Model calls made, several per turn when the model uses tools.
    request_count: usize = 0,
    input_tokens: i64 = 0,
    /// Portion of input_tokens the provider served from its prompt cache.
    cached_input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    reasoning_output_tokens: i64 = 0,
    ttft_sum: f64 = 0,
    ttft_count: usize = 0,
    /// Output-token throughput across the model's requests.
    rate: RateAccumulator = .{},
    /// AI Credits the provider billed, in billionths of a credit, summed over
    /// the requests that report them.
    nano_ai_credits: i64 = 0,
    /// Requests whose usage carried AI Credits (GitHub Copilot only).
    ai_credit_requests: usize = 0,
    /// US dollars the priced requests cost, in billionths of a dollar.
    nano_usd: i64 = 0,
    /// Requests priced in US dollars.
    priced_requests: usize = 0,
    /// Requests whose provider bills in US dollars (OpenCode Zen only),
    /// priced or not.
    usd_requests: usize = 0,
};

pub const ModelEntry = struct {
    model_key: []const u8,
    stats: PerModelStats,
};

/// How a request's usage relates to the turn it belongs to. A struct rather
/// than two adjacent booleans: at a call site `false, true` names nothing, and
/// transposing them compiles — silently marking every rate `~` forever, since
/// the estimated flag is sticky.
pub const TurnCompletion = struct {
    /// Whether `usage` was derived from character counts because the provider
    /// reported none, rather than reported by the provider.
    estimated: bool = false,
    /// Whether this was the turn's final request, so the turn counter advances.
    complete: bool = false,
};

pub const SessionStats = struct {
    allocator: std.mem.Allocator,
    models: std.ArrayList(ModelEntry),
    active_model_index: ?usize = null,
    start_time: std.Io.Clock.Timestamp,
    session_id: []const u8 = "",

    // Per-turn streaming state used to reconcile estimates with final usage.
    current_turn_input: i64 = 0,
    current_turn_output: i64 = 0,
    current_turn_reasoning: i64 = 0,
    current_turn_ttft: ?f64 = null,
    /// Whether the usage being finalized was estimated rather than reported.
    current_turn_estimated: bool = false,

    /// What is known about the USD prices of the model being called.
    current_prices: pricing.ModelPrices = .not_billed,
    /// Nano-USD charged since the turn began, or null when none of its
    /// requests were priced.
    turn_usd: ?i64 = null,
    /// Whether a USD-billed request in the turn could not be priced.
    turn_usd_missing: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) SessionStats {
        return .{
            .allocator = allocator,
            .models = .empty,
            .start_time = std.Io.Clock.Timestamp.now(io, .awake),
        };
    }

    pub fn deinit(self: *SessionStats) void {
        self.models.deinit(self.allocator);
    }

    /// Set what is known about the prices of the model about to be called.
    /// `.not_billed` leaves costs quiet, which is how providers that do not
    /// bill in USD behave.
    pub fn setPrices(self: *@This(), prices: pricing.ModelPrices) void {
        self.current_prices = prices;
    }

    /// Whether the model being called bills in US dollars, whether or not its
    /// price is known.
    pub fn billsUsd(self: *const @This()) bool {
        return std.meta.activeTag(self.current_prices) != .not_billed;
    }

    /// What the last turn cost in US dollars, or null when none of its
    /// requests were priced. Partial when a request in it could not be priced.
    pub fn turnUsd(self: *const @This()) ?token_stats.Usd {
        const nano = self.turn_usd orelse return null;
        return .{ .nano = nano, .partial = self.turn_usd_missing };
    }

    /// Start a new turn's USD accumulator. Every request the turn makes,
    /// compaction summaries included, adds to it.
    pub fn beginUsdTurn(self: *@This()) void {
        self.turn_usd = null;
        self.turn_usd_missing = false;
    }

    fn activeModelStats(self: *@This()) *PerModelStats {
        const index = self.active_model_index.?;
        std.debug.assert(index < self.models.items.len);
        return &self.models.items[index].stats;
    }

    /// Begin tracking a new model call. Input tokens are known up front and are
    /// added to the running total immediately so cancellation still records them.
    pub fn beginTurn(
        self: *@This(),
        model_key: []const u8,
        input_tokens: i64,
    ) std.mem.Allocator.Error!void {
        for (self.models.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.model_key, model_key)) {
                self.active_model_index = i;
                break;
            }
        } else {
            try self.models.append(self.allocator, .{ .model_key = model_key, .stats = .{} });
            self.active_model_index = self.models.items.len - 1;
        }
        std.debug.assert(std.mem.eql(
            u8,
            self.models.items[self.active_model_index.?].model_key,
            model_key,
        ));

        self.activeModelStats().request_count += 1;
        self.current_turn_input = input_tokens;
        self.current_turn_output = 0;
        self.current_turn_reasoning = 0;
        self.current_turn_ttft = null;
        self.activeModelStats().input_tokens += input_tokens;
    }

    /// Add output tokens as they stream in. The caller is responsible for
    /// estimating from content deltas; finalizeTurn reconciles with provider
    /// usage when the turn ends.
    pub fn addStreamingOutput(self: *@This(), output_tokens: i64, reasoning_output_tokens: ?i64) void {
        const stats = self.activeModelStats();
        stats.output_tokens += output_tokens;
        self.current_turn_output += output_tokens;
        if (reasoning_output_tokens) |r| {
            stats.reasoning_output_tokens += r;
            self.current_turn_reasoning += r;
        }
    }

    /// Record time-to-first-token for the current turn. Safe to call multiple
    /// times; only the first value is kept.
    pub fn addFirstTokenTiming(self: *@This(), ttft_seconds: f64) void {
        if (self.current_turn_ttft != null) return;
        const stats = self.activeModelStats();
        stats.ttft_sum += ttft_seconds;
        stats.ttft_count += 1;
        self.current_turn_ttft = ttft_seconds;
    }

    /// Reconcile the streamed estimates with authoritative provider usage and,
    /// if the turn loop iteration is complete, increment the turn counter.
    pub fn finalizeTurn(self: *@This(), usage: ?openai.TurnUsage, status: TurnCompletion) void {
        const stats = self.activeModelStats();
        self.current_turn_estimated = status.estimated;
        // A USD-billed request with no usage reported cannot be priced either.
        if (usage == null and self.billsUsd()) {
            stats.usd_requests += 1;
            self.turn_usd_missing = true;
        }
        if (usage) |u| {
            stats.input_tokens += u.input_tokens - self.current_turn_input;
            stats.cached_input_tokens += u.cached_input_tokens orelse 0;
            if (u.nano_ai_credits) |nano| {
                stats.nano_ai_credits += nano;
                stats.ai_credit_requests += 1;
            }
            switch (self.current_prices) {
                .not_billed => {},
                .unknown => {
                    stats.usd_requests += 1;
                    self.turn_usd_missing = true;
                },
                .priced => |rates| {
                    const cost = rates.cost(
                        u.input_tokens,
                        u.cached_input_tokens orelse 0,
                        u.cache_write_input_tokens orelse 0,
                        u.output_tokens,
                    );
                    stats.usd_requests += 1;
                    stats.nano_usd += cost;
                    stats.priced_requests += 1;
                    self.turn_usd = (self.turn_usd orelse 0) + cost;
                },
            }

            // Providers count reasoning tokens inside the output total; track
            // them separately so totals are not double-counted.
            const reasoning = u.reasoning_output_tokens orelse 0;
            const plain_output = @max(@as(i64, 0), u.output_tokens - reasoning);
            stats.output_tokens += plain_output - self.current_turn_output;

            if (u.reasoning_output_tokens) |r| {
                stats.reasoning_output_tokens += r - self.current_turn_reasoning;
                self.current_turn_reasoning = r;
            }

            stats.rate.add(u, self.current_turn_estimated);

            if (u.time_to_first_token_seconds) |t| {
                if (self.current_turn_ttft == null) {
                    stats.ttft_sum += t;
                    stats.ttft_count += 1;
                    self.current_turn_ttft = t;
                }
            }
        }

        if (status.complete) stats.turn_count += 1;
    }

    fn totalTurns(self: *const @This()) usize {
        var total: usize = 0;
        for (self.models.items) |entry| {
            total += entry.stats.turn_count;
        }
        return total;
    }

    /// Total tokens consumed this session across all models, with reasoning
    /// tokens added back so the sum matches the per-turn `in + out` semantics
    /// (SessionStats.output_tokens excludes reasoning).
    pub fn totalTokens(self: *const @This()) i64 {
        var total: i64 = 0;
        for (self.models.items) |entry| {
            total += entry.stats.input_tokens + entry.stats.output_tokens + entry.stats.reasoning_output_tokens;
        }
        return total;
    }

    /// AI Credits billed this session across all models, or null when no
    /// request reported any (every provider but GitHub Copilot). Partial when
    /// a billed model has requests that reported no cost.
    pub fn totalAiCredits(self: *const @This()) ?token_stats.AiCredits {
        var total: token_stats.AiCredits = .{ .nano = 0 };
        var reported = false;
        for (self.models.items) |entry| {
            if (entry.stats.ai_credit_requests == 0) continue;
            total.nano += entry.stats.nano_ai_credits;
            total.partial = total.partial or entry.stats.ai_credit_requests < entry.stats.request_count;
            reported = true;
        }
        return if (reported) total else null;
    }

    /// US dollars billed this session across all models, or null when no
    /// request was billed in USD (every provider but OpenCode Zen). Partial
    /// when a USD-billed model has requests that could not be priced, even if
    /// none of its requests were priced at all.
    pub fn totalUsd(self: *const @This()) ?token_stats.Usd {
        var total: token_stats.Usd = .{ .nano = 0 };
        var reported = false;
        for (self.models.items) |entry| {
            if (entry.stats.usd_requests == 0) continue;
            total.nano += entry.stats.nano_usd;
            total.partial = total.partial or entry.stats.priced_requests < entry.stats.usd_requests;
            reported = true;
        }
        return if (reported) total else null;
    }

    /// Whether any request this session could be priced in US dollars.
    fn anyPricedUsd(self: *const @This()) bool {
        for (self.models.items) |entry| {
            if (entry.stats.priced_requests > 0) return true;
        }
        return false;
    }

    pub fn print(self: *const @This(), io: std.Io, writer: *std.Io.Writer) !void {
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        const elapsed_ns = self.start_time.raw.durationTo(now.raw).nanoseconds;
        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;

        const session_label = if (self.session_id.len > 0)
            try std.fmt.allocPrint(self.allocator, "─── Session: {s} ───", .{self.session_id})
        else
            try std.fmt.allocPrint(self.allocator, "─── Session Stats ───", .{});
        defer self.allocator.free(session_label);
        try writer.print("\n{s}{s}{s}\n", .{ ansi.dim, session_label, ansi.reset });
        var session_turns_buf: [32]u8 = undefined;
        try writer.print("  Turns:               {s}\n", .{token_stats.formatGrouped(&session_turns_buf, self.totalTurns())});
        if (self.totalAiCredits()) |credits| {
            var credits_buf: [40]u8 = undefined;
            try writer.print("  AI credits:          {s}\n", .{token_stats.formatCredits(&credits_buf, credits.nano)});
        }
        if (self.totalUsd()) |usd| {
            var usd_buf: [40]u8 = undefined;
            // Without a single priced request the total is unknown, not free.
            const amount = if (self.anyPricedUsd()) token_stats.formatUsd(&usd_buf, usd.nano) else "n/a";
            try writer.print("  Cost (USD):          {s}{s}\n", .{
                amount,
                if (usd.partial) "+" else "",
            });
        }
        for (self.models.items) |entry| {
            const stats = entry.stats;
            if (stats.turn_count == 0 and stats.input_tokens == 0 and stats.output_tokens == 0) continue;
            try writer.print("\n{s}─── {s} ───{s}\n", .{ ansi.dim, entry.model_key, ansi.reset });
            var turns_buf: [32]u8 = undefined;
            const turns = token_stats.formatGrouped(&turns_buf, stats.turn_count);
            if (stats.turn_count == 0) {
                try writer.print("  Turns:               {s} (no completed turns)\n", .{turns});
            } else {
                try writer.print("  Turns:               {s}\n", .{turns});
            }
            var requests_buf: [32]u8 = undefined;
            try writer.print("  Requests:            {s}\n", .{token_stats.formatGrouped(&requests_buf, stats.request_count)});
            var input_buf: [32]u8 = undefined;
            var output_buf: [32]u8 = undefined;
            var reasoning_buf: [32]u8 = undefined;
            var total_buf: [32]u8 = undefined;
            const input = token_stats.formatGrouped(&input_buf, stats.input_tokens);
            if (stats.cached_input_tokens > 0) {
                var cached_buf: [32]u8 = undefined;
                try writer.print("  Input tokens:        {s} (cached: {s})\n", .{
                    input,
                    token_stats.formatGrouped(&cached_buf, stats.cached_input_tokens),
                });
            } else {
                try writer.print("  Input tokens:        {s}\n", .{input});
            }
            try writer.print("  Output tokens:       {s} (reasoning: {s})\n", .{
                token_stats.formatGrouped(&output_buf, stats.output_tokens),
                token_stats.formatGrouped(&reasoning_buf, stats.reasoning_output_tokens),
            });
            try writer.print("  Total tokens:        {s}\n", .{token_stats.formatGrouped(
                &total_buf,
                stats.input_tokens + stats.output_tokens + stats.reasoning_output_tokens,
            )});
            if (stats.ai_credit_requests > 0) {
                var credits_buf: [40]u8 = undefined;
                const credits = token_stats.formatCredits(&credits_buf, stats.nano_ai_credits);
                if (stats.ai_credit_requests < stats.request_count) {
                    try writer.print("  AI credits:          {s} (reported for {d} of {d} requests)\n", .{ credits, stats.ai_credit_requests, stats.request_count });
                } else {
                    try writer.print("  AI credits:          {s}\n", .{credits});
                }
            }
            if (stats.usd_requests > 0) {
                var usd_buf: [40]u8 = undefined;
                const usd = if (stats.priced_requests > 0)
                    token_stats.formatUsd(&usd_buf, stats.nano_usd)
                else
                    "n/a";
                if (stats.priced_requests < stats.usd_requests) {
                    try writer.print("  Cost (USD):          {s} (reported for {d} of {d} requests)\n", .{ usd, stats.priced_requests, stats.usd_requests });
                } else {
                    try writer.print("  Cost (USD):          {s}\n", .{usd});
                }
            }
            if (stats.rate.tokensPerSecond()) |tps| {
                var coverage_buf: [24]u8 = undefined;
                if (token_stats.reportableRate(tps)) {
                    const tilde = if (stats.rate.estimated) "~" else "";
                    // A rate covering only some requests describes part of the
                    // output, so say which part rather than implying the whole.
                    if (stats.rate.coversAllOutput()) {
                        try writer.print("  Avg tokens/sec:      {s}{d:.1}\n", .{ tilde, tps });
                    } else {
                        try writer.print("  Avg tokens/sec:      {s}{d:.1} ({s} of output)\n", .{
                            tilde,
                            tps,
                            token_stats.formatTokens(&coverage_buf, stats.rate.tokens),
                        });
                    }
                }
            }
            if (stats.ttft_count > 0) {
                try writer.print("  Avg TTFT:            {d:.2}s\n", .{stats.ttft_sum / @as(f64, @floatFromInt(stats.ttft_count))});
            }
        }
        try writer.print("\n  Session duration:    {d:.1}s\n", .{elapsed_s});

        try writer.print("\n{s}─── Memory ───{s}\n", .{ ansi.dim, ansi.reset });
        if (memory.getMemoryStats(self.allocator, io)) |stats| {
            var buf_a: [32]u8 = undefined;
            var buf_b: [32]u8 = undefined;
            try writer.print("  {s:<21}{s}\n", .{ memory.resident_label, memory.formatBytes(&buf_a, stats.resident) });
            try writer.print("  {s:<21}{s}\n", .{ memory.private_label, memory.formatBytes(&buf_b, stats.private) });
        } else |_| {
            try writer.print("  {s:<21}N/A\n", .{memory.resident_label});
            try writer.print("  {s:<21}N/A\n", .{memory.private_label});
        }

        try writer.flush();
    }
};

test "RateAccumulator weights a long answer over a tiny fast request" {
    var rate: RateAccumulator = .{};
    // A 2-token tool call at 1000 tok/s...
    rate.add(.{ .input_tokens = 0, .output_tokens = 2, .tokens_per_second = 1000.0 }, false);
    // ...and a 500-token answer at 50 tok/s.
    rate.add(.{ .input_tokens = 0, .output_tokens = 500, .tokens_per_second = 50.0 }, false);

    // A plain mean would say 525 tok/s; the weighted rate is close to the
    // answer's 50, because that is where the tokens went.
    const tps = rate.tokensPerSecond().?;
    try std.testing.expectApproxEqAbs(@as(f64, 50.2), tps, 0.1);
}

test "RateAccumulator prefers the provider-reported rate over the local window" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .tokens_per_second = 50.0, .decode_seconds = 2.0 }, false);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), rate.tokensPerSecond().?, 0.001);
    // 100 tokens at 50 tok/s implies 2 seconds of decoding.
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), rate.seconds, 0.001);
}

test "RateAccumulator falls back to the local window" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 200, .decode_seconds = 4.0 }, false);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), rate.tokensPerSecond().?, 0.001);
}

test "RateAccumulator ignores a provider rate of zero" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .tokens_per_second = 0, .decode_seconds = 2.0 }, false);
    // A zero rate is not a measurement, so the local window decides.
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), rate.tokensPerSecond().?, 0.001);
}

test "RateAccumulator skips requests with no output or no timing" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 10, .output_tokens = 0, .decode_seconds = 1.0 }, false);
    rate.add(.{ .input_tokens = 10, .output_tokens = 5 }, false);
    rate.add(.{ .input_tokens = 10, .output_tokens = 5, .decode_seconds = 0 }, false);
    try std.testing.expectEqual(@as(i64, 0), rate.tokens);
    try std.testing.expectEqual(@as(?f64, null), rate.tokensPerSecond());
}

test "RateAccumulator treats a negative provider rate as absent" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .tokens_per_second = -1, .decode_seconds = 2.0 }, false);
    try std.testing.expectEqual(@as(i64, 100), rate.tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), rate.tokensPerSecond().?, 0.001);
}

test "RateAccumulator reports no rate for an empty accumulator" {
    const rate: RateAccumulator = .{};
    try std.testing.expectEqual(@as(?f64, null), rate.tokensPerSecond());
}

test "SessionStats.print reports the token-weighted rate, not a mean of rates" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    // A 2-token tool call at 1000 tok/s and a 500-token answer at 50 tok/s.
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 2, .tokens_per_second = 1000.0 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500, .tokens_per_second = 50.0 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    // A mean of the two rates would read 525.0; the weighted rate is 50.2.
    try std.testing.expect(std.mem.indexOf(u8, written, "Avg tokens/sec:      50.2\n") != null);
}

test "SessionStats.print omits the rate when no request could be timed" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Avg tokens/sec") == null);
}

test "SessionStats.print marks a rate built from estimated usage with a tilde" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    // The provider sent no usage, so the token count is a chars/4 guess.
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500, .decode_seconds = 2.0 }, .{ .estimated = true, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    // The footer marks the same turn `~`, so /stats must agree rather than
    // presenting a guessed numerator next to a real clock reading as exact.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Avg tokens/sec:      ~250.0\n") != null);
}

test "SessionStats.print leaves a reported rate unmarked" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500, .decode_seconds = 2.0 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Avg tokens/sec:      250.0\n") != null);
}

test "RateAccumulator counts reasoning tokens inside the output total" {
    var rate: RateAccumulator = .{};
    // Adapter contract: `output_tokens` is the provider's completion total and
    // already includes reasoning, with `reasoning_output_tokens` a subset of it.
    // Every adapter follows this (see the OpenAI `completion_tokens` mapping and
    // `finalizeTurn`, which subtracts reasoning to report plain output). If one
    // ever reported reasoning outside `output_tokens`, a reasoning model's rate
    // would be deflated by exactly its thinking fraction, so this test pins the
    // convention: 100 output of which 60 is reasoning must count as 100, not 40.
    rate.add(.{
        .input_tokens = 0,
        .output_tokens = 100,
        .reasoning_output_tokens = 60,
        .decode_seconds = 2.0,
    }, false);

    try std.testing.expectEqual(@as(i64, 100), rate.tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), rate.tokensPerSecond().?, 0.001);
}

test "RateAccumulator stays marked once any request was estimated" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .decode_seconds = 2.0 }, false);
    try std.testing.expect(!rate.estimated);
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .decode_seconds = 2.0 }, true);
    // The marker cannot be recovered once mixed, so it must stick.
    try std.testing.expect(rate.estimated);
}

test "SessionStats.print omits a rate that would round to 0.0" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    // 1 token over 100 seconds is 0.01 tok/s, which would print as "0.0".
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 1, .decode_seconds = 100.0 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Avg tokens/sec") == null);
}

test "RateAccumulator knows when it covers only part of the output" {
    var rate: RateAccumulator = .{};
    // A timed request and an untimed one: the rate describes only the first.
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .decode_seconds = 2.0 }, false);
    rate.add(.{ .input_tokens = 0, .output_tokens = 300 }, false);

    try std.testing.expectEqual(@as(i64, 100), rate.tokens);
    try std.testing.expectEqual(@as(i64, 400), rate.seen_tokens);
    try std.testing.expect(!rate.coversAllOutput());
}

test "RateAccumulator covers all output when every request was timed" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .decode_seconds = 2.0 }, false);
    rate.add(.{ .input_tokens = 0, .output_tokens = 300, .decode_seconds = 4.0 }, false);

    try std.testing.expectEqual(@as(i64, 400), rate.tokens);
    try std.testing.expect(rate.coversAllOutput());
}

test "RateAccumulator ignores requests that produced no output when measuring coverage" {
    var rate: RateAccumulator = .{};
    rate.add(.{ .input_tokens = 10, .output_tokens = 0, .decode_seconds = 1.0 }, false);
    rate.add(.{ .input_tokens = 0, .output_tokens = 100, .decode_seconds = 2.0 }, false);
    // A request with nothing to say does not make the rate partial.
    try std.testing.expectEqual(@as(i64, 100), rate.seen_tokens);
    try std.testing.expect(rate.coversAllOutput());
}

test "reportableRate rejects rates that would print as zero" {
    try std.testing.expect(!token_stats.reportableRate(0));
    try std.testing.expect(!token_stats.reportableRate(0.049));
    try std.testing.expect(!token_stats.reportableRate(-1));
    try std.testing.expect(!token_stats.reportableRate(std.math.inf(f64)));
    try std.testing.expect(!token_stats.reportableRate(std.math.nan(f64)));
    try std.testing.expect(token_stats.reportableRate(token_stats.min_reportable_tps));
    try std.testing.expect(token_stats.reportableRate(42.0));
}

test "SessionStats.print says when the rate covers only part of the output" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500, .decode_seconds = 2.0 }, .{ .estimated = false, .complete = false });
    // This request reported tokens but no timing, so the rate describes only
    // the first request's tokens.
    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Avg tokens/sec:      250.0 (500 of output)\n") != null);
}

test "SessionStats begins turn with input tokens" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 100);
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(i64, 100), model_stats.input_tokens);
    try std.testing.expectEqual(@as(i64, 0), model_stats.output_tokens);
    try std.testing.expectEqual(@as(usize, 0), model_stats.turn_count);
}

test "SessionStats accumulates streaming output" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, null);
    stats.addStreamingOutput(3, 2);
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(i64, 10), model_stats.input_tokens);
    try std.testing.expectEqual(@as(i64, 8), model_stats.output_tokens);
    try std.testing.expectEqual(@as(i64, 2), model_stats.reasoning_output_tokens);
}

test "SessionStats records TTFT once" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.addFirstTokenTiming(0.5);
    stats.addFirstTokenTiming(0.7);
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 1), model_stats.ttft_count);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), model_stats.ttft_sum, 0.001);
}

test "SessionStats finalizes turn and reconciles usage" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, null);
    stats.addFirstTokenTiming(0.5);
    stats.finalizeTurn(.{
        .input_tokens = 12,
        .output_tokens = 8,
        .reasoning_output_tokens = 1,
        .tokens_per_second = 10.0,
        .time_to_first_token_seconds = 0.4,
    }, .{ .estimated = false, .complete = true });

    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 1), model_stats.turn_count);
    try std.testing.expectEqual(@as(i64, 12), model_stats.input_tokens);
    try std.testing.expectEqual(@as(i64, 7), model_stats.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), model_stats.ttft_count);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0), model_stats.rate.tokensPerSecond().?, 0.001);
    try std.testing.expectEqual(@as(i64, 1), model_stats.reasoning_output_tokens);
}

test "SessionStats keeps partial tokens on cancelled turn" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 20);
    stats.addStreamingOutput(7, null);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 0), model_stats.turn_count);
    try std.testing.expectEqual(@as(i64, 20), model_stats.input_tokens);
    try std.testing.expectEqual(@as(i64, 7), model_stats.output_tokens);
}

test "SessionStats attributes usage to correct model" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, null);
    stats.finalizeTurn(.{ .input_tokens = 12, .output_tokens = 8 }, .{ .estimated = false, .complete = true });

    try stats.beginTurn("model-b", 20);
    stats.addStreamingOutput(4, null);
    stats.finalizeTurn(.{ .input_tokens = 22, .output_tokens = 6 }, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(@as(usize, 2), stats.models.items.len);
    try std.testing.expectEqualStrings("model-a", stats.models.items[0].model_key);
    try std.testing.expectEqualStrings("model-b", stats.models.items[1].model_key);

    const model_a = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 1), model_a.turn_count);
    try std.testing.expectEqual(@as(i64, 12), model_a.input_tokens);
    try std.testing.expectEqual(@as(i64, 8), model_a.output_tokens);

    const model_b = &stats.models.items[1].stats;
    try std.testing.expectEqual(@as(usize, 1), model_b.turn_count);
    try std.testing.expectEqual(@as(i64, 22), model_b.input_tokens);
    try std.testing.expectEqual(@as(i64, 6), model_b.output_tokens);

    try std.testing.expectEqual(@as(usize, 2), stats.totalTurns());
}

test "SessionStats reuses existing model entry" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 5 }, .{ .estimated = false, .complete = true });

    try stats.beginTurn("model-a", 8);
    stats.finalizeTurn(.{ .input_tokens = 8, .output_tokens = 4 }, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(@as(usize, 1), stats.models.items.len);
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 2), model_stats.turn_count);
    try std.testing.expectEqual(@as(i64, 18), model_stats.input_tokens);
    try std.testing.expectEqual(@as(i64, 9), model_stats.output_tokens);
}

test "SessionStats skips models without finalized turns" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    try stats.beginTurn("model-a", 10);
    stats.finalizeTurn(.{ .input_tokens = 10, .output_tokens = 5 }, .{ .estimated = false, .complete = true });

    try stats.beginTurn("model-b", 8);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    try std.testing.expectEqual(@as(usize, 2), stats.models.items.len);
    try std.testing.expectEqual(@as(usize, 1), stats.totalTurns());
}

test "SessionStats.print per-model total includes reasoning tokens" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, 3);
    stats.finalizeTurn(.{ .input_tokens = 12, .output_tokens = 8, .reasoning_output_tokens = 3 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    // 12 in + 5 plain out + 3 reasoning = 20.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Total tokens:        20") != null);
}

test "SessionStats.print groups large token counts with commas" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 1_234_567);
    stats.finalizeTurn(.{ .input_tokens = 1_234_567, .output_tokens = 89_012, .reasoning_output_tokens = 2_345 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "Input tokens:        1,234,567") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Output tokens:       86,667 (reasoning: 2,345)") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Total tokens:        1,323,579") != null);
}

test "SessionStats.print shows cached share of input tokens" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 900);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 5, .cached_input_tokens = 800 }, .{ .estimated = false, .complete = true });
    try stats.beginTurn("model-a", 1_900);
    stats.finalizeTurn(.{ .input_tokens = 2_000, .output_tokens = 5, .cached_input_tokens = 1_000 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Input tokens:        3,000 (cached: 1,800)") != null);
}

test "SessionStats.print groups large turn counts with commas" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 1);
    stats.models.items[0].stats.turn_count = 12_345;

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "Turns:               12,345") != null);
}

test "SessionStats.print shows model with partial turn" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(2, null);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();

    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "model-a") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "no completed turns") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Input tokens:        10") != null);
}

test "SessionStats.print includes memory section" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();

    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "─── Memory ───") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, memory.resident_label) != null);
    try std.testing.expect(std.mem.indexOf(u8, written, memory.private_label) != null);
}

test "SessionStats totalTokens sums input output and reasoning across models" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, null);
    stats.finalizeTurn(.{ .input_tokens = 12, .output_tokens = 8, .reasoning_output_tokens = 1 }, .{ .estimated = false, .complete = true });

    try stats.beginTurn("model-b", 20);
    stats.addStreamingOutput(4, null);
    stats.finalizeTurn(.{ .input_tokens = 22, .output_tokens = 6 }, .{ .estimated = false, .complete = true });

    // model-a: 12 in + 7 plain out + 1 reasoning = 20; model-b: 22 + 6 = 28.
    try std.testing.expectEqual(@as(i64, 48), stats.totalTokens());
}

test "SessionStats totalTokens is zero for an empty session" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try std.testing.expectEqual(@as(i64, 0), stats.totalTokens());
}

test "SessionStats totalTokens includes reasoning tokens" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 10);
    stats.addStreamingOutput(5, 3);
    stats.finalizeTurn(.{ .input_tokens = 12, .output_tokens = 8, .reasoning_output_tokens = 3 }, .{ .estimated = false, .complete = true });

    // 12 in + 5 plain out (8 - 3) + 3 reasoning = 20.
    try std.testing.expectEqual(@as(i64, 20), stats.totalTokens());
}

test "SessionStats.print starts one blank line below the output before it" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.startsWith(u8, output.written(), "\n" ++ ansi.dim ++ "─── Session Stats ───"));
}

test "SessionStats.print counts every request a turn makes" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    // One turn: a tool call, then the reply that follows its result.
    try stats.beginTurn("model-a", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 200);
    stats.finalizeTurn(.{ .input_tokens = 200, .output_tokens = 5 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "  Turns:               1\n  Requests:            2\n") != null);
}

test "SessionStats sums the AI Credits each request reports" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5, .nano_ai_credits = 250_000_000 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 200);
    stats.finalizeTurn(.{ .input_tokens = 200, .output_tokens = 5, .nano_ai_credits = 500_000_000 }, .{ .estimated = false, .complete = true });
    try stats.beginTurn("model-a", 300);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(i64, 750_000_000), model_stats.nano_ai_credits);
    try std.testing.expectEqual(@as(usize, 2), model_stats.ai_credit_requests);
}

test "SessionStats.print shows AI Credits per model and for the session" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5, .nano_ai_credits = 1_234_500_000_000 }, .{ .estimated = false, .complete = true });
    try stats.beginTurn("model-b", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5, .nano_ai_credits = 71_277_500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "  Turns:               2\n  AI credits:          1,234.57\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "  AI credits:          1,234.50\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "  AI credits:          0.07\n") != null);
}

test "SessionStats.print says when some requests reported no AI Credits" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5, .nano_ai_credits = 2_000_000_000 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 200);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "  AI credits:          2.00 (reported for 1 of 2 requests)\n") != null);
}

test "SessionStats.totalAiCredits is partial only when a billed model missed a cost" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("billed", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5, .nano_ai_credits = 2_000_000_000 }, .{ .estimated = false, .complete = true });
    // A model that never reports credits leaves the total complete.
    try stats.beginTurn("unbilled", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5 }, .{ .estimated = false, .complete = true });
    try std.testing.expectEqual(token_stats.AiCredits{ .nano = 2_000_000_000 }, stats.totalAiCredits().?);

    try stats.beginTurn("billed", 200);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });
    try std.testing.expectEqual(token_stats.AiCredits{ .nano = 2_000_000_000, .partial = true }, stats.totalAiCredits().?);
}

test "SessionStats.print omits AI Credits when no request reports them" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 100);
    stats.finalizeTurn(.{ .input_tokens = 100, .output_tokens = 5 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "AI credits") == null);
}

// ── USD costs ────────────────────────────────────────────────────────

/// $1 per million input tokens and $2 per million output tokens.
const cheap_pricing = pricing.ModelPricing{
    .base = .{ .input = 1_000_000_000, .output = 2_000_000_000 },
};

test "SessionStats prices a request with the rates set for the model" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = cheap_pricing });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    // 1,000 in * $1/M + 500 out * $2/M = $0.002.
    try std.testing.expectEqual(token_stats.Usd{ .nano = 2_000_000 }, stats.turnUsd().?);
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(i64, 2_000_000), model_stats.nano_usd);
    try std.testing.expectEqual(@as(usize, 1), model_stats.priced_requests);
}

test "SessionStats prices a long prompt with the rates above its tier" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    // $1/M below 200K tokens, $3/M above it.
    stats.setPrices(.{ .priced = .{
        .base = .{ .input = 1_000_000_000, .output = 2_000_000_000 },
        .tiers = &.{.{
            .prompt_tokens_gt = 200_000,
            .rate = .{ .input = 3_000_000_000, .output = 2_000_000_000 },
        }},
    } });
    try stats.beginTurn("model-a", 300_000);
    stats.finalizeTurn(.{ .input_tokens = 300_000, .output_tokens = 0 }, .{ .estimated = false, .complete = true });

    // 300,000 * $3/M = $0.90.
    try std.testing.expectEqual(token_stats.Usd{ .nano = 900_000_000 }, stats.turnUsd().?);
}

test "SessionStats adds every request in a turn to its cost" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = cheap_pricing });
    stats.beginUsdTurn();
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = false });
    // A compaction summary between requests is charged the same way.
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(token_stats.Usd{ .nano = 4_000_000 }, stats.turnUsd().?);

    stats.beginUsdTurn();
    try std.testing.expectEqual(@as(?token_stats.Usd, null), stats.turnUsd());
}

test "SessionStats marks a turn partial when one request was unpriced" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = cheap_pricing });
    stats.beginUsdTurn();
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = false });
    stats.setPrices(.unknown);
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(token_stats.Usd{ .nano = 2_000_000, .partial = true }, stats.turnUsd().?);
}

test "SessionStats leaves costs out when the model has no prices" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(@as(?token_stats.Usd, null), stats.turnUsd());
    try std.testing.expectEqual(@as(i64, 0), stats.models.items[0].stats.nano_usd);
    try std.testing.expectEqual(@as(usize, 0), stats.models.items[0].stats.priced_requests);
    try std.testing.expectEqual(@as(?token_stats.Usd, null), stats.totalUsd());
}

test "SessionStats.totalUsd sums priced requests and marks a partial total" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = cheap_pricing });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = true });

    try std.testing.expectEqual(token_stats.Usd{ .nano = 2_000_000, .partial = true }, stats.totalUsd().?);
}

test "SessionStats marks a total partial when a USD model has no prices" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.unknown);
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    try std.testing.expect(stats.billsUsd());
    try std.testing.expectEqual(@as(?token_stats.Usd, null), stats.turnUsd());
    const model_stats = &stats.models.items[0].stats;
    try std.testing.expectEqual(@as(usize, 1), model_stats.usd_requests);
    try std.testing.expectEqual(@as(usize, 0), model_stats.priced_requests);
    // Zen billed the request even though its price is unknown, so the zero
    // total must not read as complete.
    try std.testing.expectEqual(token_stats.Usd{ .nano = 0, .partial = true }, stats.totalUsd().?);
}

test "SessionStats.print shows an unknown cost as n/a with a plus" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.unknown);
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "  Cost (USD):          n/a+\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "  Cost (USD):          n/a (reported for 0 of 1 requests)\n") != null);
}

test "SessionStats.print shows the cost per model and for the session" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = .{ .base = .{ .input = 1_000_000_000, .output = 2_000_000_000 } } });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "  Turns:               1\n  Cost (USD):          $0.002\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "  Cost (USD):          $0.002\n") != null);
}

test "SessionStats.print says when some requests were unpriced" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    stats.setPrices(.{ .priced = cheap_pricing });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = false });
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(null, .{ .estimated = false, .complete = false });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "  Cost (USD):          $0.002 (reported for 1 of 2 requests)\n") != null);
}

test "SessionStats.print omits cost when no request was priced" {
    var stats = SessionStats.init(std.testing.allocator, std.testing.io);
    defer stats.deinit();
    try stats.beginTurn("model-a", 1_000);
    stats.finalizeTurn(.{ .input_tokens = 1_000, .output_tokens = 500 }, .{ .estimated = false, .complete = true });

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try stats.print(std.testing.io, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Cost (USD)") == null);
}
