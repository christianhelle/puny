const std = @import("std");
const ansi = @import("ansi.zig");
const terminal = @import("terminal.zig");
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

fn frameFor(elapsed_ns: u64) []const u8 {
    const index = (elapsed_ns / frame_interval_ns) % frames.len;
    return frames[@intCast(index)];
}

/// Elapsed time as a compact counter: nothing under a second, whole seconds
/// under a minute, then minutes and seconds. Ticking faster than once a second
/// would only add noise.
fn formatElapsed(buf: []u8, elapsed_ns: u64) []const u8 {
    const seconds = elapsed_ns / std.time.ns_per_s;
    if (seconds == 0) return "";
    var writer = std.Io.Writer.fixed(buf);
    if (seconds < 60) {
        writer.print("{d}s", .{seconds}) catch return "";
    } else {
        writer.print("{d}m {d}s", .{ seconds / 60, seconds % 60 }) catch return "";
    }
    return writer.buffered();
}

/// One animated frame, drawn over the row the indicator already occupies.
pub fn renderFrame(writer: *std.Io.Writer, elapsed_ns: u64) !void {
    var elapsed_buf: [24]u8 = undefined;
    const elapsed = formatElapsed(&elapsed_buf, elapsed_ns);
    try writer.writeAll(terminal.move_to_line_start);
    try writer.writeAll(terminal.clear_to_end_of_line);
    try writer.print(
        "{s}{s} Thinking...{s}{s}{s}",
        .{ ansi.dim, frameFor(elapsed_ns), if (elapsed.len > 0) " " else "", elapsed, ansi.reset },
    );
}

/// The line the animation settles to once real output follows it: the same
/// static text the indicator has always written, without frame or counter.
pub fn renderSettled(writer: *std.Io.Writer) !void {
    try writer.writeAll(terminal.move_to_line_start);
    try writer.writeAll(terminal.clear_to_end_of_line);
    try writer.print("{s}Thinking...{s}", .{ ansi.dim, ansi.reset });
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

    pub fn init(io: std.Io) @This() {
        return .{
            .start_time = std.Io.Clock.Timestamp.now(io, .awake),
        };
    }

    pub fn show(self: *const @This(), writer: *std.Io.Writer) !void {
        _ = self;
        // Output before the indicator ends its own line, so one newline leaves
        // a single blank line above it.
        try writer.print("\n{s}Thinking...{s}", .{ ansi.dim, ansi.reset });
        try writer.flush();
    }

    pub fn finish(
        self: *const @This(),
        io: std.Io,
        writer: *std.Io.Writer,
        cursor_offset: usize,
        output_ends_with_newline: bool,
        has_streamed_content: bool,
        status: Status,
        provider_ttft_seconds: ?f64,
    ) !void {
        const elapsed_seconds = if (provider_ttft_seconds) |ttft|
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
            if (cursor_offset > 0) {
                try writer.print(terminal.cursor_up, .{cursor_offset});
                try writer.writeAll(terminal.move_to_line_start);
                try writer.writeAll(terminal.delete_line);
                if (cursor_offset > 1) {
                    try writer.print(terminal.cursor_down, .{cursor_offset - 1});
                }
                try writer.writeAll(terminal.move_to_line_start);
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
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    try renderFrame(&output.writer, elapsed_ns);
    try std.testing.expectEqualStrings(expected, output.written());
}

test "renderFrame rewrites the row with the first frame" {
    try expectFrame("\x1b[G\x1b[K\x1b[2m⠋ Thinking...\x1b[0m", 0);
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

test "renderSettled writes the static line without a frame or counter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var output = std.Io.Writer.Allocating.init(arena_state.allocator());
    defer output.deinit();

    try renderSettled(&output.writer);
    try std.testing.expectEqualStrings("\x1b[G\x1b[K\x1b[2mThinking...\x1b[0m", output.written());
}
