const std = @import("std");
const ansi = @import("ansi.zig");

/// Formats a token count: exact below 10,000, one-decimal `k` notation at
/// 10,000 and above. Writes into `buf` (which must be large enough) and
/// returns a slice of it.
pub fn formatTokens(buf: []u8, n: i64) []const u8 {
    const abs_n: u64 = @intCast(@abs(n));
    if (abs_n < 10_000) {
        return std.fmt.bufPrint(buf, "{d}", .{abs_n}) catch buf[0..0];
    }
    const value: f64 = @floatFromInt(abs_n);
    return std.fmt.bufPrint(buf, "{d:.1}k", .{value / 1000.0}) catch buf[0..0];
}

/// Formats a context window the way the GitHub Copilot app labels context
/// sizes: whole thousands (`400K`), or millions to one decimal (`1.1M`, `1M`).
/// Writes into `buf` (which must be large enough) and returns a slice of it.
pub fn formatContextSize(buf: []u8, tokens: usize) []const u8 {
    if (tokens < 1000) return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch buf[0..0];
    const thousands = (tokens + 500) / 1000;
    if (thousands >= 1000) {
        const tenths_of_million = (tokens + 50_000) / 100_000;
        const whole = tenths_of_million / 10;
        const tenth = tenths_of_million % 10;
        if (tenth == 0) return std.fmt.bufPrint(buf, "{d}M", .{whole}) catch buf[0..0];
        return std.fmt.bufPrint(buf, "{d}.{d}M", .{ whole, tenth }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{d}K", .{thousands}) catch buf[0..0];
}

/// Formats a count exactly, grouping thousands with commas (`1,000,000`).
/// Use where the precise number matters and only its readability is at stake;
/// `formatTokens` is the compact alternative. Accepts any integer type so
/// callers never have to narrow a `usize` to fit. Writes into `buf` (which
/// must be large enough) and returns a slice of it.
pub fn formatGrouped(buf: []u8, n: anytype) []const u8 {
    var digits_buf: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{@abs(n)}) catch return buf[0..0];

    const separators = (digits.len - 1) / 3;
    const total = @as(usize, @intFromBool(n < 0)) + digits.len + separators;
    if (total > buf.len) return buf[0..0];

    var i: usize = 0;
    if (n < 0) {
        buf[i] = '-';
        i += 1;
    }
    for (digits, 0..) |digit, d| {
        if (d > 0 and (digits.len - d) % 3 == 0) {
            buf[i] = ',';
            i += 1;
        }
        buf[i] = digit;
        i += 1;
    }
    return buf[0..i];
}

/// Billionths of an AI Credit in one hundredth of a credit.
const nano_ai_credits_per_cent = 10_000_000;

/// AI Credits, given in billionths, rounded half up to two decimals with
/// grouped thousands, e.g. `1,234.57`. Whole-number arithmetic keeps half-cent
/// totals from rounding down. A charge too small to show as 0.01 reads
/// `<0.01`, not as free.
pub fn formatCredits(buf: *[40]u8, nano_ai_credits: i64) []const u8 {
    const nano: u64 = @intCast(@max(nano_ai_credits, 0));
    const cents = (nano + nano_ai_credits_per_cent / 2) / nano_ai_credits_per_cent;
    if (cents == 0 and nano > 0) return std.fmt.bufPrint(buf, "<0.01", .{}) catch buf[0..0];
    var whole_buf: [32]u8 = undefined;
    const whole = formatGrouped(&whole_buf, cents / 100);
    return std.fmt.bufPrint(buf, "{s}.{d:0>2}", .{ whole, cents % 100 }) catch buf[0..0];
}

/// AI Credits billed, in billionths, and whether some requests reported no
/// cost, so the total is only a lower bound.
pub const AiCredits = struct {
    nano: i64,
    partial: bool = false,
};

/// US dollars billed, in billionths of a dollar (nano-USD), and whether some
/// requests were unpriced, so the total is only a lower bound.
pub const Usd = struct {
    nano: i64,
    partial: bool = false,
};

fn partialMark(partial: bool) []const u8 {
    return if (partial) "+" else "";
}

/// Billionths of a dollar in one dollar, one cent, and one ten-thousandth of
/// a dollar.
const nano_usd_per_usd = 1_000_000_000;
const nano_usd_per_cent = 10_000_000;
const nano_usd_per_ten_thousandth = 100_000;

/// US dollars, given in billionths, rounded half up. Totals of a dollar and up
/// read with two decimals and grouped thousands (`$1,234.57`); smaller charges
/// keep up to four decimals with trailing zeros dropped (`$0.0123`, `$0.50`),
/// so a real cost never reads as free. Anything below a ten-thousandth reads
/// `<$0.0001`.
pub fn formatUsd(buf: *[40]u8, nano_usd: i64) []const u8 {
    const nano: u64 = @intCast(@max(nano_usd, 0));
    if (nano == 0) return std.fmt.bufPrint(buf, "$0.00", .{}) catch buf[0..0];
    if (nano < nano_usd_per_usd) {
        const units = (nano + nano_usd_per_ten_thousandth / 2) / nano_usd_per_ten_thousandth;
        if (units == 0) return std.fmt.bufPrint(buf, "<$0.0001", .{}) catch buf[0..0];
        if (units < 10_000) {
            var digits: [4]u8 = undefined;
            _ = std.fmt.bufPrint(&digits, "{d:0>4}", .{units}) catch return buf[0..0];
            var end: usize = digits.len;
            while (end > 2 and digits[end - 1] == '0') end -= 1;
            return std.fmt.bufPrint(buf, "$0.{s}", .{digits[0..end]}) catch buf[0..0];
        }
        // Just under a dollar, rounding to four decimals reaches one.
    }
    const cents = (nano + nano_usd_per_cent / 2) / nano_usd_per_cent;
    var whole_buf: [32]u8 = undefined;
    const whole = formatGrouped(&whole_buf, cents / 100);
    return std.fmt.bufPrint(buf, "${s}.{d:0>2}", .{ whole, cents % 100 }) catch buf[0..0];
}

test "formatUsd shows cents from a dollar up" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("$0.00", formatUsd(&buf, 0));
    try std.testing.expectEqualStrings("$1.00", formatUsd(&buf, 1_000_000_000));
    try std.testing.expectEqualStrings("$1.23", formatUsd(&buf, 1_230_000_000));
    try std.testing.expectEqualStrings("$1,234.57", formatUsd(&buf, 1_234_567_000_000));
}

test "formatUsd keeps up to four decimals below a dollar" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("$0.50", formatUsd(&buf, 500_000_000));
    try std.testing.expectEqualStrings("$0.01", formatUsd(&buf, 10_000_000));
    try std.testing.expectEqualStrings("$0.0012", formatUsd(&buf, 1_200_000));
    try std.testing.expectEqualStrings("$0.0099", formatUsd(&buf, 9_900_000));
    try std.testing.expectEqualStrings("$0.0001", formatUsd(&buf, 100_000));
}

test "formatUsd marks fractions below a ten-thousandth instead of showing free" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("<$0.0001", formatUsd(&buf, 49_999));
    try std.testing.expectEqualStrings("<$0.0001", formatUsd(&buf, 1));
}

test "formatUsd rounds half up" {
    var buf: [40]u8 = undefined;
    // Half a cent reads as five thousandths rather than rounding away.
    try std.testing.expectEqualStrings("$0.005", formatUsd(&buf, 5_000_000));
    // Half a ten-thousandth rounds up to it.
    try std.testing.expectEqualStrings("$0.0001", formatUsd(&buf, 50_000));
    // Cents round up, carrying into the dollars.
    try std.testing.expectEqualStrings("$2.00", formatUsd(&buf, 1_995_000_000));
}

/// The slowest rate worth printing. Below this a one-decimal figure reads
/// `0.0`, which looks like a stalled model rather than a slow one, so the
/// segment is left out instead. Exported so the footer, `/stats` and their
/// docs cannot drift apart on the number.
pub const min_reportable_tps = 0.05;

/// Whether `tps` is worth printing: finite and slow enough to still show a
/// non-zero digit at one decimal place.
pub fn reportableRate(tps: f64) bool {
    return std.math.isFinite(tps) and tps >= min_reportable_tps;
}

/// Everything one turn's footer line reports. A struct rather than a dozen
/// positional arguments: most of them are nullable, so at a call site
/// `null, false, null, null, null` names nothing and the compiler cannot catch
/// two of them being swapped.
pub const Footer = struct {
    /// Tokens the turn sent and received.
    turn_in: i64,
    turn_out: i64,
    /// Whether the turn's token counts were estimated rather than reported.
    turn_estimated: bool = false,
    /// Tokens the session has spent, aggregated over every turn.
    session_total: i64,
    /// The turn's generation speed, when one could be measured.
    turn_rate: ?f64 = null,
    /// Whether that rate was partly built from estimated token counts.
    rate_estimated: bool = false,
    /// Whether the rate covers only some of the turn's output.
    rate_partial: bool = false,
    /// AI Credits the turn and the session were billed (GitHub Copilot).
    turn_credits: ?AiCredits = null,
    session_credits: ?AiCredits = null,
    /// US dollars the turn and the session were billed (OpenCode Zen).
    turn_usd: ?Usd = null,
    session_usd: ?Usd = null,
    /// The terminal's width, so optional segments can be dropped rather than
    /// wrapped. Null means no budget, which is what tests and non-terminal
    /// writers use.
    width: ?usize = null,
};

fn renderFooterTo(writer: *std.Io.Writer, footer: Footer, with_rate: bool, with_cost: bool) !void {
    const tilde = if (footer.turn_estimated) "~" else "";
    var in_buf: [24]u8 = undefined;
    var out_buf: [24]u8 = undefined;
    var total_buf: [24]u8 = undefined;
    var session_buf: [24]u8 = undefined;
    try writer.print("\n{s}⏱ tokens: in {s}{s} | out {s}{s} | total {s}{s} (session {s})", .{
        ansi.dim,
        tilde,
        formatTokens(&in_buf, footer.turn_in),
        tilde,
        formatTokens(&out_buf, footer.turn_out),
        tilde,
        formatTokens(&total_buf, footer.turn_in + footer.turn_out),
        formatTokens(&session_buf, footer.session_total),
    });
    if (with_rate) {
        if (footer.turn_rate) |rate| {
            if (reportableRate(rate)) {
                const rate_tilde = if (footer.rate_estimated) "~" else "";
                const suffix: []const u8 = if (footer.rate_partial) " of output" else "";
                try writer.print(" | {s}{d:.1} tok/s{s}", .{ rate_tilde, rate, suffix });
            }
        }
    }
    if (with_cost) {
        if (footer.session_credits) |session| {
            var turn_credits_buf: [40]u8 = undefined;
            var session_credits_buf: [40]u8 = undefined;
            try writer.print(" | AI credits {s}{s} (session {s}{s})", .{
                if (footer.turn_credits) |turn| formatCredits(&turn_credits_buf, turn.nano) else "n/a",
                if (footer.turn_credits) |turn| partialMark(turn.partial) else "",
                formatCredits(&session_credits_buf, session.nano),
                partialMark(session.partial),
            });
        }
        if (footer.session_usd) |session| {
            var turn_usd_buf: [40]u8 = undefined;
            var session_usd_buf: [40]u8 = undefined;
            try writer.print(" | cost {s}{s} (session {s}{s})", .{
                if (footer.turn_usd) |turn| formatUsd(&turn_usd_buf, turn.nano) else "n/a",
                if (footer.turn_usd) |turn| partialMark(turn.partial) else "",
                formatUsd(&session_usd_buf, session.nano),
                partialMark(session.partial),
            });
        }
    }
    try writer.print("{s}\n", .{ansi.reset});
}

/// Prints the per-response token footer as a single dim line, e.g.
/// `⏱ tokens: in 140 | out 120 | total 260 (session 12.4k)`. Per-turn numbers
/// are prefixed with `~` when the turn used estimated (not provider-reported)
/// usage; the session total is an aggregate and carries no marker.
///
/// When the turn's generation speed is known the line continues with it, e.g.
/// `| 42.0 tok/s`. The segment is left out entirely when no rate could be
/// derived, so a turn that produced nothing never claims `0.0 tok/s`.
///
/// When the session was billed in AI Credits (GitHub Copilot), the line ends
/// with the turn's credits and the session's, e.g.
/// `| AI credits 0.09 (session 1.23)`. When it was billed in US dollars
/// (OpenCode Zen), it ends with those instead, e.g.
/// `| cost $0.0012 (session $0.0123)`. A total that misses some requests'
/// costs ends in `+`.
pub fn printTokenFooter(writer: *std.Io.Writer, footer: Footer) !void {
    var buf: [512]u8 = undefined;

    // Try the full line first, then drop optional segments from the right
    // until it fits. The token counts are never dropped: they are why the line
    // exists. A caller with no width budget takes the full line.
    const passes = [_]struct { rate: bool, cost: bool }{
        .{ .rate = true, .cost = true },
        .{ .rate = true, .cost = false },
        .{ .rate = false, .cost = false },
    };
    var rendered: []const u8 = "";
    for (passes) |pass| {
        var w = std.Io.Writer.fixed(&buf);
        try renderFooterTo(&w, footer, pass.rate, pass.cost);
        rendered = w.buffered();
        if (footer.width == null) break;
        if (visibleWidth(rendered) <= footer.width.?) break;
    }

    try writer.writeAll(rendered);
    try writer.flush();
}

/// Columns a rendered line occupies: its bytes minus the ANSI escapes and the
/// leading newline that positions it, none of which take a column.
fn visibleWidth(line: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            // Skip a CSI sequence: ESC '[' ... final byte in @-~.
            i += 1;
            if (i < line.len and line[i] == '[') {
                i += 1;
                while (i < line.len and (line[i] < 0x40 or line[i] > 0x7e)) i += 1;
                if (i < line.len) i += 1;
            }
            continue;
        }
        if (line[i] == '\n') {
            i += 1;
            continue;
        }
        width += 1;
        i += 1;
    }
    return width;
}

test "printTokenFooter drops optional segments to fit the terminal" {
    const full = Footer{
        .turn_in = 140,
        .turn_out = 120,
        .session_total = 1234,
        .turn_rate = 42.0,
        .turn_usd = .{ .nano = 1_200_000 },
        .session_usd = .{ .nano = 12_300_000 },
    };

    var wide = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer wide.deinit();
    var f = full;
    f.width = 200;
    try printTokenFooter(&wide.writer, f);
    // Room for everything.
    try std.testing.expect(std.mem.indexOf(u8, wide.written(), "tok/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide.written(), "cost") != null);

    var narrow = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer narrow.deinit();
    f.width = 72;
    try printTokenFooter(&narrow.writer, f);
    // Cost goes first, then speed, so the token counts survive.
    try std.testing.expect(std.mem.indexOf(u8, narrow.written(), "tok/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow.written(), "cost") == null);
    try std.testing.expect(std.mem.indexOf(u8, narrow.written(), "⏱ tokens:") != null);
    try std.testing.expect(visibleWidth(narrow.written()) <= 72);
}

test "printTokenFooter keeps the token counts when nothing else fits" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .session_total = 1234,
        .turn_rate = 42.0,
        .session_usd = .{ .nano = 12_300_000 },
        .width = 10,
    });
    // Even an impossible budget leaves the numbers, which cannot be dropped.
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter never wraps a full line on a wide terminal" {
    // The line the diff was built around: tokens, speed and cost together.
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 12400,
        .turn_out = 8900,
        .turn_estimated = true,
        .session_total = 1_234_000,
        .turn_rate = 128.5,
        .rate_partial = true,
        .turn_credits = .{ .nano = 1_234_500_000_000 },
        .session_credits = .{ .nano = 9_876_500_000_000, .partial = true },
        .width = 120,
    });
    try std.testing.expect(visibleWidth(out.written()) <= 120);
}

test "visibleWidth ignores ANSI escapes and the leading newline" {
    try std.testing.expectEqual(@as(usize, 0), visibleWidth("\n" ++ ansi.dim ++ ansi.reset ++ "\n"));
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("\n" ++ ansi.dim ++ "abc" ++ ansi.reset));
    try std.testing.expectEqual(@as(usize, 5), visibleWidth("12345"));
    try std.testing.expectEqual(@as(usize, 0), visibleWidth(""));
}

test "formatGrouped separates thousands with commas" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatGrouped(&buf, 0));
    try std.testing.expectEqualStrings("999", formatGrouped(&buf, 999));
    try std.testing.expectEqualStrings("1,000", formatGrouped(&buf, 1000));
    try std.testing.expectEqualStrings("12,345", formatGrouped(&buf, 12345));
    try std.testing.expectEqualStrings("1,000,000", formatGrouped(&buf, 1_000_000));
}

test "formatGrouped accepts unsigned counts without narrowing them" {
    var buf: [32]u8 = undefined;
    const turns: usize = 12_345;
    try std.testing.expectEqualStrings("12,345", formatGrouped(&buf, turns));
    try std.testing.expectEqualStrings("18,446,744,073,709,551,615", formatGrouped(&buf, std.math.maxInt(u64)));
}

test "formatGrouped keeps the sign of negative counts" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("-1", formatGrouped(&buf, -1));
    try std.testing.expectEqualStrings("-1,234", formatGrouped(&buf, -1234));
}

test "formatGrouped groups the extremes of i64" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("9,223,372,036,854,775,807", formatGrouped(&buf, std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("-9,223,372,036,854,775,808", formatGrouped(&buf, std.math.minInt(i64)));
}

test "formatGrouped yields an empty slice when the buffer is too small" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("", formatGrouped(&buf, 1000));
}

test "formatTokens prints exact numbers below ten thousand" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatTokens(&buf, 0));
    try std.testing.expectEqualStrings("999", formatTokens(&buf, 999));
    try std.testing.expectEqualStrings("9999", formatTokens(&buf, 9999));
}

test "formatTokens uses k notation at ten thousand and above" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("10.0k", formatTokens(&buf, 10000));
    try std.testing.expectEqualStrings("12.0k", formatTokens(&buf, 12000));
    try std.testing.expectEqualStrings("12.4k", formatTokens(&buf, 12400));
    try std.testing.expectEqualStrings("12.5k", formatTokens(&buf, 12500));
}

test "formatTokens prints absolute value for negative numbers" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1234", formatTokens(&buf, -1234));
    try std.testing.expectEqualStrings("12.4k", formatTokens(&buf, -12400));
}

test "printTokenFooter defaults every optional segment off" {
    // The struct means a caller names only what it has. With nothing but the
    // four required fields, the line is tokens alone.
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{ .turn_in = 140, .turn_out = 120, .session_total = 1234 });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter renders exact numbers on a single dim line" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter prefixes tilde when the turn was estimated" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = true,
        .session_total = 1234,
        .turn_rate = null,
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in ~140 | out ~120 | total ~260 (session 1234)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter ends with the AI Credits billed for the turn and the session" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .turn_credits = .{ .nano = 90_000_000 },
        .session_credits = .{ .nano = 1_230_000_000 },
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234) | AI credits 0.09 (session 1.23)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter marks a turn with no reported cost as unknown, not free" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .session_credits = .{ .nano = 1_230_000_000 },
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| AI credits n/a (session 1.23)" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter marks totals that miss some requests' costs with a plus" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .turn_credits = .{ .nano = 50_000_000, .partial = true },
        .session_credits = .{ .nano = 1_230_000_000, .partial = true },
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| AI credits 0.05+ (session 1.23+)" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter shows a reported zero-cost turn as 0.00" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .turn_credits = .{ .nano = 0 },
        .session_credits = .{ .nano = 1_230_000_000 },
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| AI credits 0.00 (session 1.23)" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter ends with the USD cost of the turn and the session" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .turn_usd = .{ .nano = 1_200_000 },
        .session_usd = .{ .nano = 12_300_000 },
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234) | cost $0.0012 (session $0.0123)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter marks a turn with no known price as n/a" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .session_usd = .{ .nano = 12_300_000 },
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| cost n/a (session $0.0123)" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter marks USD totals that miss some requests with a plus" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
        .turn_usd = .{ .nano = 500_000, .partial = true },
        .session_usd = .{ .nano = 12_300_000, .partial = true },
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| cost $0.0005+ (session $0.0123+)" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter renders session total in k notation" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 12400,
        .turn_rate = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "session 12.4k") != null);
}

test "printTokenFooter renders large turns in k notation" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try @call(.never_inline, printTokenFooter, .{ &out.writer, Footer{ .turn_in = 10000, .turn_out = 23000, .session_total = 90000 } });
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "in 10.0k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "out 23.0k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "total 33.0k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "session 90.0k") != null);
}

test "printTokenFooter shows the turn's generation speed after the session total" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 42.0,
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234) | 42.0 tok/s" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter puts the speed before the AI Credits segment" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 42.0,
        .turn_credits = .{ .nano = 90_000_000 },
        .session_credits = .{ .nano = 1_230_000_000 },
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234) | 42.0 tok/s | AI credits 0.09 (session 1.23)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter puts the speed before the USD cost segment" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 12.3,
        .turn_usd = .{ .nano = 1_200_000 },
        .session_usd = .{ .nano = 12_300_000 },
    });
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234) | 12.3 tok/s | cost $0.0012 (session $0.0123)" ++ ansi.reset ++ "\n",
        out.written(),
    );
}

test "printTokenFooter marks an estimated rate with a tilde" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 42.0,
        .rate_estimated = true,
    });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| ~42.0 tok/s" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter marks the rate independently of the token totals" {
    // The rate covers whichever requests had timing, which can be a different
    // set from the token totals, so each carries its own marker.
    var estimated_tokens = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer estimated_tokens.deinit();
    try printTokenFooter(&estimated_tokens.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = true,
        .session_total = 1234,
        .turn_rate = 42.0,
    });
    const tokens_text = estimated_tokens.written();
    try std.testing.expect(std.mem.indexOf(u8, tokens_text, "in ~140") != null);
    try std.testing.expect(std.mem.endsWith(u8, tokens_text, "| 42.0 tok/s" ++ ansi.reset ++ "\n"));

    var estimated_rate = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer estimated_rate.deinit();
    try printTokenFooter(&estimated_rate.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 42.0,
        .rate_estimated = true,
    });
    const rate_text = estimated_rate.written();
    try std.testing.expect(std.mem.indexOf(u8, rate_text, "in 140") != null);
    try std.testing.expect(std.mem.endsWith(u8, rate_text, "| ~42.0 tok/s" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter marks a rate that covers only part of the output" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 600,
        .turn_out = 600,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 42.0,
        .rate_partial = true,
    });
    // Without the suffix a partial rate is indistinguishable from a complete one.
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "| 42.0 tok/s of output" ++ ansi.reset ++ "\n"));
}

test "printTokenFooter renders low and high speeds with one decimal" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 3.7,
    });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "| 3.7 tok/s") != null);

    var fast = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer fast.deinit();
    try printTokenFooter(&fast.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 128.5,
    });
    try std.testing.expect(std.mem.indexOf(u8, fast.written(), "| 128.5 tok/s") != null);
}

test "printTokenFooter omits the speed segment when no rate is known" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = null,
    });
    // Byte-identical to the line before the segment existed.
    try std.testing.expectEqualStrings(
        "\n" ++ ansi.dim ++ "⏱ tokens: in 140 | out 120 | total 260 (session 1234)" ++ ansi.reset ++ "\n",
        out.written(),
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "tok/s") == null);
}

test "printTokenFooter omits a zero or non-finite speed rather than showing it" {
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64) }) |rate| {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try printTokenFooter(&out.writer, .{
            .turn_in = 140,
            .turn_out = 120,
            .turn_estimated = false,
            .session_total = 1234,
            .turn_rate = rate,
        });
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "tok/s") == null);
    }
}

test "printTokenFooter omits a speed that would round to 0.0" {
    // 0.04 tok/s renders as "0.0", which reads as a stalled model.
    for ([_]f64{ 0.001, 0.02, 0.049 }) |rate| {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try printTokenFooter(&out.writer, .{
            .turn_in = 140,
            .turn_out = 120,
            .turn_estimated = false,
            .session_total = 1234,
            .turn_rate = rate,
        });
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "tok/s") == null);
    }
}

test "printTokenFooter keeps the slowest speed that still shows a digit" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try printTokenFooter(&out.writer, .{
        .turn_in = 140,
        .turn_out = 120,
        .turn_estimated = false,
        .session_total = 1234,
        .turn_rate = 0.05,
    });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "| 0.1 tok/s") != null);
}

test "formatTokens handles single digit and negative inputs" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1", formatTokens(&buf, 1));
    try std.testing.expectEqualStrings("1", formatTokens(&buf, -1));
    try std.testing.expectEqualStrings("9999", formatTokens(&buf, -9999));
}

test "formatContextSize labels context windows as the Copilot app does" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("400K", formatContextSize(&buf, 400_000));
    try std.testing.expectEqualStrings("328K", formatContextSize(&buf, 328_000));
    try std.testing.expectEqualStrings("918K", formatContextSize(&buf, 917_504));
    try std.testing.expectEqualStrings("950K", formatContextSize(&buf, 950_000));
    try std.testing.expectEqualStrings("1M", formatContextSize(&buf, 1_000_000));
    try std.testing.expectEqualStrings("1M", formatContextSize(&buf, 1_048_576));
    try std.testing.expectEqualStrings("1.1M", formatContextSize(&buf, 1_064_000));
    try std.testing.expectEqualStrings("1.1M", formatContextSize(&buf, 1_050_000));
    try std.testing.expectEqualStrings("8K", formatContextSize(&buf, 8_192));
    try std.testing.expectEqualStrings("512", formatContextSize(&buf, 512));
}

test "formatCredits marks a charge below a hundredth instead of showing it as free" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("<0.01", formatCredits(&buf, 3_400_000));
    try std.testing.expectEqualStrings("0.00", formatCredits(&buf, 0));
    try std.testing.expectEqualStrings("0.01", formatCredits(&buf, 5_000_000));
}

test "formatCredits rounds half-cent totals up" {
    var buf: [40]u8 = undefined;
    // As f64, 0.145 * 100 is 14.499999999999998 and would round to 0.14.
    try std.testing.expectEqualStrings("0.15", formatCredits(&buf, 145_000_000));
    try std.testing.expectEqualStrings("1.01", formatCredits(&buf, 1_005_000_000));
    try std.testing.expectEqualStrings("1.00", formatCredits(&buf, 1_004_999_999));
}
