const std = @import("std");
const ansi = @import("ansi.zig");
const terminal = @import("terminal.zig");
const text_width = @import("markdown/width.zig");
const local_time = @import("../core/local_time.zig");
const input_bar = @import("input_bar.zig");

/// How long one spinner frame stays on screen.
pub const frame_interval_ns: u64 = 90 * std.time.ns_per_ms;

/// Frames the spinner cycles through. Braille dots read as a single moving
/// cell and are one column wide, so the line never changes width.
const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// Runs the spinner. Set once at startup: it needs a terminal on stdout to
/// erase and rewrite its row, and no flow of output may be disturbed by it.
pub var animate: bool = false;

/// The spinner only draws on a terminal, and `--no-spinner` turns it off
/// there. Piped output never gets it.
pub fn resolveAnimate(no_spinner: bool, stdout_is_tty: bool) bool {
    return !no_spinner and stdout_is_tty;
}

/// The indicator currently showing its row, if any. Written and read under
/// `input_bar.screen_lock`, by the request thread when it starts and stops and
/// by the settle hook before output lands below the row.
var active: ?*ThinkingIndicator = null;

/// How long the animator sleeps between checks for a stop, so `finish` never
/// waits a whole frame.
const sleep_slice_ns: u64 = 10 * std.time.ns_per_ms;

fn frameFor(elapsed_ns: u64) []const u8 {
    const index = (elapsed_ns / frame_interval_ns) % frames.len;
    return frames[@intCast(index)];
}

/// Elapsed time as a compact counter: nothing under a second, whole seconds
/// under a minute, then minutes and seconds, then hours and minutes. Ticking
/// faster than once a second would only add noise.
fn formatElapsed(buf: []u8, elapsed_ns: u64) []const u8 {
    const seconds = elapsed_ns / std.time.ns_per_s;
    if (seconds == 0) return "";
    var writer = std.Io.Writer.fixed(buf);
    if (seconds < 60) {
        writer.print("{d}s", .{seconds}) catch return "";
    } else if (seconds < 3600) {
        writer.print("{d}m {d}s", .{ seconds / 60, seconds % 60 }) catch return "";
    } else {
        writer.print("{d}h {d}m", .{ seconds / 3600, seconds % 3600 / 60 }) catch return "";
    }
    return writer.buffered();
}

/// One animated frame, drawn over the row the indicator already occupies.
/// Measures the terminal every frame, so a resize narrow enough to push the
/// row past the edge falls back to the static line on the next frame.
pub fn renderFrame(writer: *std.Io.Writer, elapsed_ns: u64) !void {
    try renderFrameFitting(writer, elapsed_ns, terminal.terminalWidth());
}

/// The word the row has always shown, shared by the static and animated rows
/// and by the cell count that decides whether either fits.
const label = "Thinking...";

/// Cells the frame, its space, and the label take: the frame is measured with
/// the same width table as the counter, so an ambiguous-width glyph cannot
/// break the spare-column rule.
const row_cells = text_width.displayWidth(frames[0]) + 1 + text_width.displayWidth(label);

/// Draws the animated row when it fits in `available` columns, and the static
/// row when the frame and counter would reach the terminal's edge. A null
/// width means the terminal could not report one, so the full row is drawn.
fn renderFrameFitting(writer: *std.Io.Writer, elapsed_ns: u64, available: ?usize) !void {
    var elapsed_buf: [24]u8 = undefined;
    const elapsed = formatElapsed(&elapsed_buf, elapsed_ns);
    try writer.writeAll(terminal.move_to_line_start);
    try writer.writeAll(terminal.clear_to_end_of_line);
    // Keep one column spare: a row that reaches the last column leaves the
    // terminal in a pending-wrap state, so the next frame could land a row
    // down instead of rewriting this one.
    const counter_cells = if (elapsed.len > 0) 1 + text_width.displayWidth(elapsed) else 0;
    const label_fits = if (available) |columns| row_cells < columns else true;
    const full_fits = if (available) |columns| row_cells + counter_cells < columns else true;
    if (!label_fits) {
        try writeStaticLabelFitting(writer, available);
        return;
    }
    // The frame matters more than the count, so shed the counter before
    // giving the animation up entirely.
    const counter = if (full_fits) elapsed else "";
    try writer.print(
        "{s}{s} {s}{s}{s}{s}",
        .{ ansi.dim, frameFor(elapsed_ns), label, if (counter.len > 0) " " else "", counter, ansi.reset },
    );
}

fn writeStaticLabel(writer: *std.Io.Writer) !void {
    try writer.print("{s}{s}{s}", .{ ansi.dim, label, ansi.reset });
}

/// The same row, cut to the columns the terminal reports so the fallback never
/// wraps to the next row and drags the following frames down with it.
fn writeStaticLabelFitting(writer: *std.Io.Writer, available: ?usize) !void {
    const shown = if (available) |columns| text_width.prefixFitting(label, columns) else label;
    try writer.print("{s}{s}{s}", .{ ansi.dim, shown, ansi.reset });
}

/// The line the animation settles to once real output follows it: the same
/// static text the indicator has always written, without frame or counter.
pub fn renderSettled(writer: *std.Io.Writer) !void {
    try writer.writeAll(terminal.move_to_line_start);
    try writer.writeAll(terminal.clear_to_end_of_line);
    try writeStaticLabel(writer);
}

pub const Status = enum {
    done,
    cancelled,
    interrupted,
    error_,
};

pub const ThinkingIndicator = struct {
    start_time: std.Io.Clock.Timestamp,
    /// Formats the wall-clock time shown after the thought duration. Tests
    /// swap it for a fixed clock.
    local_time: *const fn (std.Io, *local_time.Buffer) []const u8 = local_time.format,
    io: std.Io = undefined,
    /// The animator's thread, when one is running.
    thread: ?std.Thread = null,
    /// Tells the animator to stop. Also set by the settle hook, which fires
    /// just before output lands below the row and ends the animation.
    stop: std.atomic.Value(bool) = .{ .raw = false },
    /// Set once the row is rewritten as static text. The animator may not draw
    /// after that, because the cursor is no longer on the indicator's row.
    settled: bool = false,
    /// Set once a settlement rewrite has run under `screen_lock`, even if the
    /// write failed. Later hooks and `stopAnimation` must not rewrite the
    /// cursor's line, which may now hold streamed output.
    settle_attempted: bool = false,
    /// Set once a frame has been drawn. Until then the row still reads exactly
    /// as `show` wrote it, so there is nothing to settle.
    painted: bool = false,
    /// How long one frame stays up. Overridable so tests can animate without
    /// waiting on the production cadence.
    interval_ns: u64 = frame_interval_ns,
    /// Wall time to the last painted frame, captured when the row settles.
    /// `finish` reports this instead of the provider's TTFT so the final
    /// duration agrees with the counter the user watched.
    settled_elapsed_ns: ?u64 = null,

    pub fn init(io: std.Io) @This() {
        return .{
            .start_time = std.Io.Clock.Timestamp.now(io, .awake),
            .io = io,
        };
    }

    pub fn show(self: *@This(), writer: *std.Io.Writer) !void {
        // Output before the indicator ends its own line, so one newline leaves
        // a single blank line above it. This is also what an animated line
        // settles back to, so a response too fast to see a frame costs nothing.
        try writer.writeAll("\n");
        try writeStaticLabel(writer);
        try writer.flush();
        if (!animate) return;
        const out = input_bar.global.out orelse return;

        // Registered before the thread starts, so no frame can be drawn on a
        // row the settle hook does not know about. The lock covers the shared
        // state, which the animator and the hook read under it.
        input_bar.screen_lock.lock();
        defer input_bar.screen_lock.unlock();

        self.settled = false;
        self.settle_attempted = false;
        self.painted = false;
        self.settled_elapsed_ns = null;
        self.stop.store(false, .monotonic);

        active = self;
        input_bar.pre_write_hook = settleIfPending;
        self.thread = std.Thread.spawn(.{}, run, .{ self, out }) catch null;
        if (self.thread == null) {
            input_bar.pre_write_hook = null;
            active = null;
        }
    }

    /// Stops the animator and forgets the indicator, so nothing outlives the
    /// request that owns it. Safe to call more than once.
    pub fn stopAnimation(self: *@This()) void {
        self.stop.store(true, .monotonic);
        {
            // The lock is released before the join: the animator may be waiting
            // for it inside a frame, and joining under it would deadlock.
            input_bar.screen_lock.lock();
            defer input_bar.screen_lock.unlock();
            // Every exit path ends here. A failed stream still stops its
            // animator below. If an earlier settlement attempt failed, the
            // cursor's line may now hold streamed output, so it is not
            // rewritten again.
            self.settleRow();
            if (active) |current| {
                if (current == self) {
                    active = null;
                    input_bar.pre_write_hook = null;
                }
            }
        }
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    /// Rewrites a painted row as plain, static text. Runs under
    /// `input_bar.screen_lock`, so no frame can land after the rewrite. A
    /// failed write is still remembered: once this returns, later callers must
    /// not rewrite a line the cursor may have left behind.
    fn settleRow(self: *@This()) void {
        if (!self.painted or self.settled or self.settle_attempted) return;
        const out = input_bar.global.out orelse return;
        self.settle_attempted = true;
        const now = std.Io.Clock.Timestamp.now(self.io, .awake);
        const elapsed_ns = self.start_time.raw.durationTo(now.raw).nanoseconds;
        renderSettled(out) catch return;
        out.flush() catch return;
        // Read back by `finish`, so the final duration is the number the
        // counter was showing rather than a second, differently measured one.
        self.settled_elapsed_ns = if (elapsed_ns > 0) @intCast(elapsed_ns) else 0;
        self.settled = true;
    }

    pub fn finish(
        self: *@This(),
        io: std.Io,
        writer: *std.Io.Writer,
        cursor_offset: usize,
        output_ends_with_newline: bool,
        has_streamed_content: bool,
        status: Status,
        provider_ttft_seconds: ?f64,
    ) !void {
        self.stopAnimation();
        const elapsed_seconds = if (self.settled_elapsed_ns) |settled_ns|
            @as(f64, @floatFromInt(settled_ns)) / std.time.ns_per_s
        else if (provider_ttft_seconds) |ttft|
            ttft
        else blk: {
            const now = std.Io.Clock.Timestamp.now(io, .awake);
            const elapsed_ns = self.start_time.raw.durationTo(now.raw).nanoseconds;
            break :blk @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
        };

        var time_buf: local_time.Buffer = undefined;
        var buf: [64 + time_buf.len]u8 = undefined;
        const message = switch (status) {
            .done => try formatThought(&buf, elapsed_seconds, self.local_time(io, &time_buf)),
            .cancelled => "Cancelled.",
            .interrupted => "Interrupted.",
            .error_ => "Error.",
        };

        if (status != .done and has_streamed_content) {
            return;
        }

        if (status == .done and has_streamed_content) {
            // Delete the indicator row rather than blanking it, so the output
            // below moves up into its place instead of leaving an empty line.
            // A zero offset has no row to rewind to, and CSI 0 A would move up
            // one row anyway.
            if (rowOnScreen(cursor_offset)) {
                try writer.print(terminal.cursor_up, .{cursor_offset});
                try writer.writeAll(terminal.move_to_line_start);
                try writer.writeAll(terminal.delete_line);
                if (cursor_offset > 1) {
                    try writer.print(terminal.cursor_down, .{cursor_offset - 1});
                }
                try writer.writeAll(terminal.move_to_line_start);
            } else if (cursor_offset > 0) {
                // A response taller than the terminal scrolled the row away,
                // so there is nothing to delete and no rewinding to it. Start
                // the message on the last row output owns, inside the bar's
                // scroll region, so it scrolls there rather than landing in
                // the rows the bar erases when it leaves.
                if (input_bar.global.lastOutputRow()) |row| {
                    try writer.print(terminal.cursor_to_row, .{row});
                }
            }
            if (output_ends_with_newline) {
                try writer.print("\n{s}{s}{s}\n", .{ ansi.dim, message, ansi.reset });
            } else {
                try writer.print("\n\n{s}{s}{s}\n", .{ ansi.dim, message, ansi.reset });
            }
        } else {
            try writer.writeAll(terminal.move_to_line_start);
            try writer.writeAll(terminal.clear_to_end_of_line);
            try writer.print("{s}{s}{s}\n", .{ ansi.dim, message, ansi.reset });
        }

        try writer.flush();
    }
};

/// Whether the row the indicator wrote is still on screen. A response taller
/// than the terminal scrolls it into scrollback, where no rewind reaches it:
/// the terminal stops at the top of the screen, and the delete would take a
/// line of the answer instead of the indicator's row.
fn rowOnScreen(cursor_offset: usize) bool {
    if (cursor_offset == 0) return false;
    const limit = input_bar.global.lastOutputRow() orelse terminal.terminalHeight() orelse return true;
    return cursor_offset < limit;
}

/// Animates the row until the request stops or output lands below it. Runs on
/// its own thread because the request itself blocks waiting on the provider.
fn run(self: *ThinkingIndicator, out: *std.Io.Writer) void {
    const interval = @max(self.interval_ns, 1);
    const slice = @max(@min(sleep_slice_ns, interval), 1);
    while (true) {
        var waited: u64 = 0;
        while (waited < interval) {
            if (self.stop.load(.monotonic)) return;
            self.io.sleep(.{ .nanoseconds = @intCast(slice) }, .awake) catch return;
            waited += slice;
        }

        // The lock makes a frame one write as far as the terminal is concerned,
        // so it can neither land inside streamed output nor after it.
        input_bar.screen_lock.lock();
        if (self.stop.load(.monotonic) or self.settled) {
            input_bar.screen_lock.unlock();
            return;
        }
        const painted = paintFrame(self, out);
        if (painted) self.painted = true;
        input_bar.screen_lock.unlock();
        if (!painted) return;
    }
}

fn paintFrame(self: *const ThinkingIndicator, out: *std.Io.Writer) bool {
    const now = std.Io.Clock.Timestamp.now(self.io, .awake);
    const elapsed = self.start_time.raw.durationTo(now.raw).nanoseconds;
    renderFrame(out, if (elapsed > 0) @intCast(elapsed) else 0) catch return false;
    // A flush that fails means the frame never reached the terminal, so stop
    // rather than loop against a dead descriptor.
    out.flush() catch return false;
    return true;
}

/// Runs under `input_bar.screen_lock` before the screen writer emits output.
/// That is the last moment the indicator's row is still the cursor's row, so
/// the animation ends here and the row goes back to plain, static text.
fn settleIfPending() anyerror!void {
    const self = active orelse return;
    if (self.settled or self.settle_attempted) return;
    // Ends the animation even when no frame was drawn: the row still has to
    // stop being the animator's target as soon as output lands below it.
    self.stop.store(true, .monotonic);
    if (!self.painted) return;
    self.settleRow();
}

fn formatThought(buf: []u8, elapsed_seconds: f64, time_of_day: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    if (elapsed_seconds < 0.01) {
        try writer.writeAll("Thought for <0.01s");
    } else {
        try writer.print("Thought for {d:.2}s", .{elapsed_seconds});
    }
    if (time_of_day.len > 0) try writer.print(" ({s})", .{time_of_day});
    return writer.buffered();
}

fn fixedLocalTime(_: std.Io, _: *local_time.Buffer) []const u8 {
    return "2026-10-23 10:15:00";
}

fn noLocalTime(_: std.Io, _: *local_time.Buffer) []const u8 {
    return "";
}

fn testIndicator() ThinkingIndicator {
    var indicator = ThinkingIndicator.init(std.testing.io);
    indicator.local_time = fixedLocalTime;
    return indicator;
}

test "show writes a thinking hint" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    const previous_animate = animate;
    defer animate = previous_animate;
    animate = false;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.show(&output.writer);
    try std.testing.expectEqualStrings("\n\x1b[2mThinking...\x1b[0m", output.written());
}

test "finish prints done message with provider ttft" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 0, false, false, .done, 1.5);
    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThought for 1.50s (2026-10-23 10:15:00)\x1b[0m\n", output.written());
}

test "finish reports the settled counter instead of the provider ttft" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    var indicator = testIndicator();
    indicator.painted = true;
    indicator.settled_elapsed_ns = 3 * std.time.ns_per_s;

    const previous_out = input_bar.global.out;
    defer input_bar.global.out = previous_out;
    input_bar.global.out = null;

    try indicator.finish(std.testing.io, &output.writer, 0, false, false, .done, 0.5);

    try std.testing.expectEqualStrings(
        "\x1b[G\x1b[K\x1b[2mThought for 3.00s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish with streamed content deletes the indicator row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 2, true, true, .done, 0.5);
    try std.testing.expectEqualStrings(
        "\x1b[2A\x1b[G\x1b[M\x1b[1B\x1b[G\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish deletes the indicator row when output streamed right below it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 1, false, true, .done, 2.0);
    try std.testing.expectEqualStrings(
        "\x1b[1A\x1b[G\x1b[M\x1b[G\n\n\x1b[2mThought for 2.00s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish suppresses the message when cancelled with streamed content" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 0, false, true, .cancelled, null);
    try std.testing.expectEqualStrings("", output.written());
}

test "finish reports cancelled, interrupted, and error statuses" {
    const statuses = [_]Status{ .cancelled, .interrupted, .error_ };
    const expected = [_][]const u8{ "Cancelled.", "Interrupted.", "Error." };
    for (statuses, expected) |status, msg| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var output = std.Io.Writer.Allocating.init(arena);
        defer output.deinit();

        var indicator = testIndicator();
        try indicator.finish(std.testing.io, &output.writer, 0, false, false, status, null);
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(arena, "\x1b[G\x1b[K\x1b[2m{s}\x1b[0m\n", .{msg}),
            output.written(),
        );
    }
}

test "finish reports sub-10ms thinking as a rounded message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 0, false, false, .done, 0.001);
    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThought for <0.01s (2026-10-23 10:15:00)\x1b[0m\n", output.written());
}

test "finish deletes the indicator row when called out of line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try @call(.never_inline, ThinkingIndicator.finish, .{ &indicator, std.testing.io, &output.writer, 2, true, true, .done, 0.5 });
    try std.testing.expectEqualStrings(
        "\x1b[2A\x1b[G\x1b[M\x1b[1B\x1b[G\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish with streamed content but no row offset does not rewind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 0, true, true, .done, 0.5);
    try std.testing.expectEqualStrings(
        "\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

/// Puts the shared bar up at a known size for the tests that check where the
/// message lands, and puts back whatever they found.
const BarState = struct {
    active: bool,
    rows: usize,

    fn install(rows: usize) BarState {
        const saved = BarState{ .active = input_bar.global.active, .rows = input_bar.global.rows };
        input_bar.global.active = true;
        input_bar.global.rows = rows;
        return saved;
    }

    fn restore(self: BarState) void {
        input_bar.global.active = self.active;
        input_bar.global.rows = self.rows;
    }
};

test "finish rewinds while the indicator row is still on screen" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    const bar = BarState.install(24);
    defer bar.restore();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    // 21 rows above the last output row (22) is still reachable.
    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 21, true, true, .done, 0.5);
    try std.testing.expectEqualStrings(
        "\x1b[21A\x1b[G\x1b[M\x1b[20B\x1b[G\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish prints from the last output row when the response outgrew the screen" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    const bar = BarState.install(24);
    defer bar.restore();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    // 23 rows of answer have scrolled the indicator's row out of reach: the
    // message belongs on the bar's last output row, with no rewind at all.
    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 23, true, true, .done, 0.5);
    try std.testing.expectEqualStrings(
        "\x1b[22;1H\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finish leaves a reasoning-only turn on its row even with the bar up" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    const bar = BarState.install(24);
    defer bar.restore();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 0, false, true, .done, 0.5);
    try std.testing.expectEqualStrings(
        "\n\n\x1b[2mThought for 0.50s (2026-10-23 10:15:00)\x1b[0m\n",
        output.written(),
    );
}

test "finished indicator leaves a single blank line above the thought message" {
    const FakeScreen = @import("fake_screen.zig").FakeScreen;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    try output.writer.writeAll("> prompt\r\n\nThinking...\n🔧 one\n🔧 two");
    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 2, false, true, .done, 0.5);

    var screen = FakeScreen{};
    defer screen.deinit(arena);
    try screen.feed(arena, output.written());
    try std.testing.expectEqualStrings(
        "> prompt\n\n🔧 one\n🔧 two\n\nThought for 0.50s (2026-10-23 10:15:00)",
        try screen.toText(arena),
    );
}

test "finish leaves out the brackets when the local time is unavailable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var indicator = ThinkingIndicator.init(std.testing.io);
    indicator.local_time = noLocalTime;
    try indicator.finish(std.testing.io, &output.writer, 0, false, false, .done, 1.5);
    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThought for 1.50s\x1b[0m\n", output.written());
}

fn expectFrame(expected: []const u8, elapsed_ns: u64) !void {
    try expectFrameAtWidth(expected, elapsed_ns, null);
}

fn expectFrameAtWidth(expected: []const u8, elapsed_ns: u64, available: ?usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    try renderFrameFitting(&output.writer, elapsed_ns, available);
    try std.testing.expectEqualStrings(expected, output.written());
}

test "renderFrame rewrites the row with the first frame" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠋ Thinking...\x1b[0m", 0);
}

test "resolveAnimate needs a terminal and no --no-spinner" {
    try std.testing.expect(resolveAnimate(false, true));
    try std.testing.expect(!resolveAnimate(true, true));
    try std.testing.expect(!resolveAnimate(false, false));
    try std.testing.expect(!resolveAnimate(true, false));
}

test "renderFrame advances a frame per interval" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠙ Thinking...\x1b[0m", frame_interval_ns);
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠋ Thinking...\x1b[0m", frame_interval_ns * frames.len);
}

test "renderFrame leaves the counter off under a second" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠴ Thinking...\x1b[0m", 500 * std.time.ns_per_ms);
}

test "renderFrame counts whole seconds past a second" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠙ Thinking... 1s\x1b[0m", std.time.ns_per_s);
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠴ Thinking... 59s\x1b[0m", 59 * std.time.ns_per_s);
}

test "renderFrame counts minutes past a minute" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠦ Thinking... 1m 0s\x1b[0m", 60 * std.time.ns_per_s);
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠇ Thinking... 2m 5s\x1b[0m", 125 * std.time.ns_per_s);
}

test "renderFrame counts hours past an hour" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠋ Thinking... 1h 15m\x1b[0m", 75 * 60 * std.time.ns_per_s);
}

test "renderFrame keeps the row while it leaves the last column free" {
    // "⠙ Thinking... 1s" is 16 cells, so 17 columns is the narrowest that
    // leaves a spare column for the cursor.
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠙ Thinking... 1s\x1b[0m", std.time.ns_per_s, 17);
    // Without a counter the row is 13 cells and fits from 14 columns up.
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠋ Thinking...\x1b[0m", 0, 14);
}

test "renderFrame sheds the counter before the frame on a narrow terminal" {
    // Frame and label take 13 cells; the counter goes first when the full row
    // would reach the terminal's edge.
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠙ Thinking...\x1b[0m", std.time.ns_per_s, 16);
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠦ Thinking...\x1b[0m", 60 * std.time.ns_per_s, 18);
}

test "renderFrame falls back to the static row when the frame would not fit" {
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2mThinking...\x1b[0m", 0, 13);
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2mThinking...\x1b[0m", std.time.ns_per_s, 13);
}

test "renderFrame truncates the static fallback to the terminal width" {
    // A terminal narrower than the label must not wrap the row, or each frame
    // would start one row lower than the last.
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2mThinking..\x1b[0m", 0, 10);
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2mThink\x1b[0m", std.time.ns_per_s, 5);
}

test "renderFrame re-checks the width so a resize is followed" {
    // A narrow frame drops the counter, and the next frame on a wider terminal
    // shows it again without restarting the indicator.
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠦ Thinking...\x1b[0m", 60 * std.time.ns_per_s, 18);
    try expectFrameAtWidth("\x1b[G\x1b[K\x1b[2m⠦ Thinking... 1m 0s\x1b[0m", 60 * std.time.ns_per_s, 30);
}

test "renderSettled writes the static line without a frame or counter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    try renderSettled(&output.writer);
    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThinking...\x1b[0m", output.written());
}

test "the animator thread paints frames until it is stopped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    var indicator = testIndicator();
    // A millisecond cadence makes one frame sure to land long before the
    // stop, so a loaded runner cannot turn a wall-clock delay into a flake.
    indicator.interval_ns = std.time.ns_per_ms;
    indicator.thread = try std.Thread.spawn(.{}, run, .{ &indicator, &output.writer });
    std.Io.sleep(std.testing.io, .{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch {};
    indicator.stopAnimation();

    const written = output.written();
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b[G\x1b[K\x1b[2m"));
    try std.testing.expect(std.mem.indexOf(u8, written, "Thinking...") != null);
    try std.testing.expect(std.mem.count(u8, written, "\x1b[G") >= 2);
    try std.testing.expect(indicator.thread == null);
}

test "the settle hook rewrites the row before output lands below it" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    var bar = input_bar.InputBar{};
    var lock: @import("../core/type_ahead.zig").SpinLock = .{};
    var buffer: [64]u8 = undefined;
    var screen = input_bar.ScreenWriter.init(&output.writer, &bar, &lock, &buffer);

    var indicator = testIndicator();
    indicator.painted = true;
    indicator.settled = false;

    const previous_out = input_bar.global.out;
    const previous_hook = input_bar.pre_write_hook;
    defer input_bar.global.out = previous_out;
    defer input_bar.pre_write_hook = previous_hook;
    defer active = null;

    input_bar.global.out = &output.writer;
    input_bar.pre_write_hook = settleIfPending;
    active = &indicator;

    // Before a frame exists the row is still exactly what `show` wrote, so the
    // hook only stops the animation: a fast response stays byte for byte the
    // same as an unanimated one.
    indicator.painted = false;
    try screen.interface.writeAll("unpainted\n");
    try screen.interface.flush();
    try std.testing.expectEqualStrings("unpainted\n", output.written());
    try std.testing.expect(indicator.stop.load(.monotonic));

    indicator.stop.store(false, .monotonic);
    indicator.painted = true;
    indicator.settled = false;

    try screen.interface.writeAll("An answer\n");
    try screen.interface.flush();

    try std.testing.expectEqualStrings(
        "unpainted\n\x1b[G\x1b[K\x1b[2mThinking...\x1b[0mAn answer\n",
        output.written(),
    );
    try std.testing.expect(indicator.settled);
}

test "finish on a failed stream settles the animated row" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    var indicator = testIndicator();
    indicator.painted = true;
    indicator.settled = false;

    const previous_out = input_bar.global.out;
    defer input_bar.global.out = previous_out;
    input_bar.global.out = &output.writer;

    try indicator.finish(std.testing.io, &output.writer, 0, false, true, .error_, null);

    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThinking...\x1b[0m", output.written());
    try std.testing.expect(indicator.settled);
}

test "stopAnimation leaves an unpainted row alone" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    var indicator = testIndicator();
    indicator.painted = false;

    const previous_out = input_bar.global.out;
    defer input_bar.global.out = previous_out;
    input_bar.global.out = &output.writer;

    indicator.stopAnimation();

    try std.testing.expectEqualStrings("", output.written());
    try std.testing.expect(!indicator.settled);
}

test "paintFrame stops the animator when the flush fails" {
    var buffer: [256]u8 = undefined;
    var failing: std.Io.Writer = .{
        .buffer = &buffer,
        .vtable = &.{ .drain = std.Io.Writer.failingDrain },
    };

    var indicator = testIndicator();
    try std.testing.expect(!paintFrame(&indicator, &failing));
}

test "a failed settlement is not retried on later writes" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var buffer: [256]u8 = undefined;
    var failing: std.Io.Writer = .{
        .buffer = &buffer,
        .vtable = &.{ .drain = std.Io.Writer.failingDrain },
    };

    var indicator = testIndicator();
    indicator.painted = true;

    const previous_out = input_bar.global.out;
    const previous_hook = input_bar.pre_write_hook;
    defer input_bar.global.out = previous_out;
    defer input_bar.pre_write_hook = previous_hook;
    defer active = null;

    input_bar.global.out = &failing;
    input_bar.pre_write_hook = settleIfPending;
    active = &indicator;

    settleIfPending() catch {};

    try std.testing.expect(!indicator.settled);
    try std.testing.expect(indicator.settle_attempted);
    try std.testing.expect(indicator.stop.load(.monotonic));

    // Output may have moved the cursor past the indicator row. A later hook,
    // and stopAnimation at finish, must leave that line alone.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var later = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer later.deinit();
    input_bar.global.out = &later.writer;

    settleIfPending() catch {};
    indicator.stopAnimation();

    try std.testing.expectEqualStrings("", later.written());
}

test "show installs and then removes the animator" {
    input_bar.test_globals_lock.lock();
    defer input_bar.test_globals_lock.unlock();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    const previous_animate = animate;
    const previous_out = input_bar.global.out;
    const previous_hook = input_bar.pre_write_hook;
    defer {
        animate = previous_animate;
        input_bar.global.out = previous_out;
        input_bar.pre_write_hook = previous_hook;
        active = null;
    }

    animate = true;
    input_bar.global.out = &output.writer;

    var indicator = testIndicator();
    try indicator.show(&output.writer);

    try std.testing.expect(active == &indicator);
    try std.testing.expect(input_bar.pre_write_hook == settleIfPending);
    try std.testing.expect(indicator.thread != null);

    indicator.stopAnimation();

    try std.testing.expect(active == null);
    try std.testing.expect(input_bar.pre_write_hook == null);
    try std.testing.expect(indicator.thread == null);
}

test "animated line settles to one row and is then deleted" {
    const FakeScreen = @import("fake_screen.zig").FakeScreen;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output = std.Io.Writer.Allocating.init(arena);
    defer output.deinit();

    try output.writer.writeAll("> prompt\r\n\n");
    try renderFrameFitting(&output.writer, 0, null);
    try renderFrameFitting(&output.writer, std.time.ns_per_s, null);
    try renderSettled(&output.writer);
    try output.writer.writeAll("\nThe answer");
    try output.writer.writeAll("\nMore of the answer");

    var indicator = testIndicator();
    try indicator.finish(std.testing.io, &output.writer, 2, false, true, .done, 0.5);

    var screen = FakeScreen{};
    defer screen.deinit(arena);
    try screen.feed(arena, output.written());
    try std.testing.expectEqualStrings(
        "> prompt\n\nThe answer\nMore of the answer\n\nThought for 0.50s (2026-10-23 10:15:00)",
        try screen.toText(arena),
    );
}
