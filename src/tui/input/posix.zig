const std = @import("std");
const cancel = @import("../../core/cancel.zig");
const common = @import("./common.zig");
const keys = @import("./keys.zig");
const line_editor = @import("./line_editor.zig");
const mention = @import("./mention.zig");
const slash_picker = @import("../slash_picker.zig");
const slash_picker_completion = @import("../completion.zig");
const sigint = @import("../../core/sigint.zig");
const terminal = @import("../terminal.zig");
const test_support = @import("../../testing/test_support.zig");

const double_tap_window_ns: i96 = 500 * std.time.ns_per_ms;

pub fn readLinePosix(
    allocator: std.mem.Allocator,
    io: std.Io,
    editor: *line_editor.LineEditor,
) !common.ReadLineResult {
    var stdin: StdinSource = .{};
    return readLineFrom(allocator, io, editor, &stdin, cancel.eraseIsCtrlH());
}

fn setBracketedPaste(editor: *line_editor.LineEditor, enable: bool) !void {
    try editor.stdout_writer.writeAll(if (enable) "\x1b[?2004h" else "\x1b[?2004l");
    try editor.stdout_writer.flush();
}

/// Edits the prompt from the bytes of `source`, which provides `read()`
/// (blocks; null at end of input), `readWithTimeout(ms)` (null when
/// nothing arrives in time), and `suspendJob()` (returns once the stopped
/// job is continued).
pub fn readLineFrom(
    allocator: std.mem.Allocator,
    io: std.Io,
    editor: *line_editor.LineEditor,
    source: anytype,
    erase_is_ctrl_h: bool,
) !common.ReadLineResult {
    const bracketed_paste = editor.multiline_enabled and (std.Io.File.stdout().isTty(io) catch false);
    return readLineFromWithPasteMode(allocator, io, editor, source, erase_is_ctrl_h, bracketed_paste);
}

fn readLineFromWithPasteMode(
    allocator: std.mem.Allocator,
    io: std.Io,
    editor: *line_editor.LineEditor,
    source: anytype,
    erase_is_ctrl_h: bool,
    bracketed_paste: bool,
) !common.ReadLineResult {
    if (bracketed_paste) try setBracketedPaste(editor, true);
    defer if (bracketed_paste) setBracketedPaste(editor, false) catch {};
    var first_esc_ts: ?std.Io.Timestamp = null;

    // One byte per pass until Enter submits, Ctrl+C interrupts, a double Esc
    // or Ctrl+D on an empty line cancels, the input ends, or a read fails.
    while (true) {
        const byte = try source.read() orelse return .eof;
        if (byte != terminal.control.esc) first_esc_ts = null;
        switch (byte) {
            '\r', '\n' => {
                try editor.moveEnd();
                return .{ .submitted = editor.line_alloc.written() };
            },
            terminal.control.del => try editor.backspace(),
            // Ctrl+Backspace, unless the terminal's Backspace itself sends ^H.
            terminal.control.bs => if (erase_is_ctrl_h) try editor.backspace() else try editor.deleteWordBackward(),
            terminal.control.etx => {
                try editor.moveEnd();
                sigint.trigger();
                return .interrupted;
            },
            // Raw mode turns the terminal's suspend key off, so stop the job
            // here and bring the prompt back once the shell continues it.
            terminal.control.sub => {
                if (bracketed_paste) try setBracketedPaste(editor, false);
                try editor.leave();
                source.suspendJob();
                if (bracketed_paste) try setBracketedPaste(editor, true);
                try editor.reshow();
            },
            // Ctrl+D deletes forward, and cancels only on an empty prompt.
            terminal.control.eot => if (editor.line_alloc.written().len == 0) return .cancelled else try editor.deleteForward(),
            terminal.control.soh => try editor.moveHome(),
            terminal.control.stx => try editor.moveLeft(),
            terminal.control.enq => try editor.moveEnd(),
            terminal.control.ack => try editor.moveRight(),
            terminal.control.vt => try editor.killToEnd(),
            terminal.control.nak => try editor.killToStart(),
            terminal.control.etb => try editor.deleteWhitespaceWordBackward(),
            terminal.control.esc => {
                // Try to interpret an escape sequence (arrow keys, etc.).
                // If nothing follows within a short window, treat as Esc.
                if (try source.readWithTimeout(terminal.escape_sequence_timeout_ms)) |next| {
                    first_esc_ts = null;
                    switch (next) {
                        // A second Esc inside the probe window is the second
                        // tap, unless a CSI follows (rxvt's Alt+arrow).
                        terminal.control.esc => {
                            if (try source.readWithTimeout(terminal.escape_sequence_timeout_ms) != terminal.csi_leader) {
                                try editor.moveEnd();
                                return .cancelled;
                            }
                            const sequence = try readCsiSequence(source);
                            if (!try handleSpecialCsi(editor, source, sequence)) {
                                try editor.handleKey(keys.withAlt(keys.decodeCsi(sequence.parameterSlice(), sequence.final)));
                            }
                        },
                        terminal.csi_leader => {
                            const sequence = try readCsiSequence(source);
                            if (!try handleSpecialCsi(editor, source, sequence)) {
                                try editor.handleKey(keys.decodeCsi(sequence.parameterSlice(), sequence.final));
                            }
                        },
                        terminal.ss3_leader => {
                            const final = try source.readWithTimeout(terminal.escape_sequence_timeout_ms) orelse continue;
                            try editor.handleKey(keys.decodeSs3(final));
                        },
                        else => {
                            const key = keys.decodeAlt(next);
                            if (key != .unknown) {
                                try editor.handleKey(key);
                            } else if (!terminal.isIgnoredControlByte(next)) {
                                // Not a recognized escape sequence; inject the byte as input.
                                try editor.append(next);
                            }
                        },
                    }
                    continue;
                }

                const now = std.Io.Timestamp.now(io, .awake);
                if (first_esc_ts) |first| {
                    const elapsed = first.durationTo(now).nanoseconds;
                    if (elapsed >= 0 and elapsed <= double_tap_window_ns) {
                        try editor.moveEnd();
                        return .cancelled;
                    }
                }
                first_esc_ts = now;
            },
            else => {
                if (terminal.isIgnoredControlByte(byte)) {
                    // Unbound control keys do nothing.
                } else if (editor.slash != null and line_editor.isSlashTrigger(byte, editor.line_alloc.written())) {
                    if (try slash_picker.completeSlash(allocator, io, editor)) {
                        try editor.moveEnd();
                        return .{ .submitted = editor.line_alloc.written() };
                    }
                } else if (byte == '@' and mention.isTrigger(editor.line_alloc.written()[0..editor.cursor])) {
                    try mention.insertMention(allocator, io, editor);
                } else {
                    try editor.append(byte);
                }
            },
        }
    }
}

const CsiSequence = struct {
    params: [16]u8,
    len: usize,
    final: u8,

    fn parameterSlice(self: *const CsiSequence) []const u8 {
        return self.params[0..self.len];
    }
};

fn handleSpecialCsi(editor: *line_editor.LineEditor, source: anytype, sequence: CsiSequence) !bool {
    const params = sequence.parameterSlice();
    if (editor.multiline_enabled and sequence.final == '~' and std.mem.eql(u8, params, "200")) {
        try readBracketedPaste(editor, source);
        return true;
    }
    if (editor.multiline_enabled and sequence.final == 'u' and std.mem.eql(u8, params, "13;2")) {
        try editor.appendSlice("\n");
        return true;
    }
    if (editor.multiline_enabled and sequence.final == '~' and std.mem.eql(u8, params, "13;2")) {
        try editor.appendSlice("\n");
        return true;
    }
    return false;
}

fn readBracketedPaste(editor: *line_editor.LineEditor, source: anytype) !void {
    const terminator = "\x1b[201~";
    var paste = std.Io.Writer.Allocating.init(editor.line_alloc.allocator);
    defer paste.deinit();
    while (try source.read()) |byte| {
        try paste.writer.writeByte(byte);
        if (std.mem.endsWith(u8, paste.written(), terminator)) {
            paste.shrinkRetainingCapacity(paste.written().len - terminator.len);
            try editor.appendPaste(paste.written());
            return;
        }
    }
    return error.IncompleteBracketedPaste;
}

/// Reads the rest of a CSI sequence after `ESC [` and decodes it. Parameter
/// bytes beyond the buffer are consumed but dropped.
fn readCsiSequence(source: anytype) !CsiSequence {
    var params: [16]u8 = undefined;
    var len: usize = 0;
    while (try source.readWithTimeout(terminal.escape_sequence_timeout_ms)) |byte| {
        // Parameter and intermediate bytes run from 0x20 to 0x3F; anything
        // else ends the sequence.
        if (byte < 0x20 or byte > 0x3F) return .{ .params = params, .len = len, .final = byte };
        if (len < params.len) {
            params[len] = byte;
            len += 1;
        }
    }
    return .{ .params = params, .len = 0, .final = 0 };
}

/// Reads terminal input from stdin (fd 0).
const StdinSource = struct {
    fn read(_: *StdinSource) !?u8 {
        var buf: [1]u8 = undefined;
        const n = std.posix.read(0, &buf) catch return error.ReadFailed;
        if (n == 0) return null;
        return buf[0];
    }

    fn readWithTimeout(_: *StdinSource, timeout_ms: i32) !?u8 {
        const posix = std.posix;
        var pfd = [1]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = undefined },
        };
        const rc = posix.poll(&pfd, timeout_ms) catch return error.ReadFailed;
        if (rc == 0) return null;
        if (pfd[0].revents & posix.POLL.IN == 0) return null;
        var buf: [1]u8 = undefined;
        const n = posix.read(0, &buf) catch return error.ReadFailed;
        if (n == 0) return null;
        return buf[0];
    }

    fn suspendJob(_: *StdinSource) void {
        cancel.suspendJob();
    }
};

/// Scripted terminal input for `readLineFrom`. A null event is a pause long
/// enough for a timed read to give up; a blocking read waits through it.
const TestSource = struct {
    events: []const ?u8,
    pos: usize = 0,
    suspends: usize = 0,

    fn read(self: *TestSource) !?u8 {
        while (self.pos < self.events.len) {
            defer self.pos += 1;
            if (self.events[self.pos]) |byte| return byte;
        }
        return null;
    }

    fn readWithTimeout(self: *TestSource, timeout_ms: i32) !?u8 {
        _ = timeout_ms;
        if (self.pos >= self.events.len) return null;
        defer self.pos += 1;
        return self.events[self.pos];
    }

    fn suspendJob(self: *TestSource) void {
        self.suspends += 1;
    }
};

const pause = [_]?u8{null};

fn input(comptime bytes: []const u8) [bytes.len]?u8 {
    var events: [bytes.len]?u8 = undefined;
    for (bytes, 0..) |byte, i| events[i] = byte;
    return events;
}

fn expectReadLine(
    events: []const ?u8,
    erase_is_ctrl_h: bool,
    expected: std.meta.Tag(common.ReadLineResult),
    expected_text: []const u8,
) !void {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    var source: TestSource = .{ .events = events };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, erase_is_ctrl_h);

    try std.testing.expectEqual(expected, std.meta.activeTag(result));
    try std.testing.expectEqualStrings(expected_text, line_alloc.written());
}

test "readLineFrom submits typed text on Enter" {
    try expectReadLine(&input("hello\r"), false, .submitted, "hello");
    try expectReadLine(&input("hi\n"), false, .submitted, "hi");
}

test "readLineFrom inserts bracketed paste as exact data without interpreting it" {
    const allocator = std.testing.allocator;
    var line_alloc = std.Io.Writer.Allocating.init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();
    editor.multiline_enabled = true;
    const payload = "/command\r\n@file\nhéllo 🧪\n\x1b[31m\n";
    var source: TestSource = .{ .events = &input("\x1b[200~" ++ payload ++ "\x1b[201~\r") };

    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, false);

    try std.testing.expectEqualStrings(payload, result.submitted);
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), payload) == null);
}

test "readLineFrom reports EOF inside bracketed paste instead of dropping it" {
    const allocator = std.testing.allocator;
    var line_alloc = std.Io.Writer.Allocating.init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();
    editor.multiline_enabled = true;
    var source: TestSource = .{ .events = &input("before\x1b[200~partial paste") };

    try std.testing.expectError(
        error.IncompleteBracketedPaste,
        readLineFrom(allocator, std.testing.io, &editor, &source, false),
    );
    try std.testing.expectEqualStrings("before", line_alloc.written());
}

test "readLineFrom recognizes reported Shift+Enter while plain Enter submits" {
    const allocator = std.testing.allocator;
    var line_alloc = std.Io.Writer.Allocating.init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();
    editor.multiline_enabled = true;
    var source: TestSource = .{ .events = &input("first\x1b[13;2usecond\r") };

    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, false);

    try std.testing.expectEqualStrings("first\nsecond", result.submitted);
}

test "readLineFrom restores bracketed paste mode on cancellation and read errors" {
    const allocator = std.testing.allocator;
    var line_alloc = std.Io.Writer.Allocating.init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();
    editor.multiline_enabled = true;
    var source: TestSource = .{ .events = &input("\x1b\x1b") };

    const cancelled = try readLineFromWithPasteMode(allocator, std.testing.io, &editor, &source, false, true);

    try std.testing.expectEqual(common.ReadLineResult.cancelled, cancelled);
    try std.testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", out.written());

    const FailedSource = struct {
        fn read(_: *@This()) !?u8 {
            return error.ReadFailed;
        }

        fn readWithTimeout(_: *@This(), _: i32) !?u8 {
            return null;
        }

        fn suspendJob(_: *@This()) void {}
    };
    out.clearRetainingCapacity();
    var failed: FailedSource = .{};

    try std.testing.expectError(
        error.ReadFailed,
        readLineFromWithPasteMode(allocator, std.testing.io, &editor, &failed, false, true),
    );
    try std.testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", out.written());
}

test "readLineFrom disables bracketed paste mode while suspended and restores it" {
    const allocator = std.testing.allocator;
    var line_alloc = std.Io.Writer.Allocating.init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();
    editor.multiline_enabled = true;
    var source: TestSource = .{ .events = &input("\x1aa\r") };

    const result = try readLineFromWithPasteMode(allocator, std.testing.io, &editor, &source, false, true);

    try std.testing.expectEqualStrings("a", result.submitted);
    try std.testing.expectEqual(@as(usize, 1), source.suspends);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\x1b[?2004h"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\x1b[?2004l"));
}

test "readLineFrom returns eof when input ends" {
    try expectReadLine(&input("hi"), false, .eof, "hi");
}

test "readLineFrom deletes a character on Backspace" {
    try expectReadLine(&input("ab\x7f\r"), false, .submitted, "a");
}

test "readLineFrom deletes a word on Ctrl+Backspace unless erase is Ctrl+H" {
    try expectReadLine(&input("one two\x08\r"), false, .submitted, "one ");
    try expectReadLine(&input("one two\x08\r"), true, .submitted, "one tw");
}

test "readLineFrom interrupts on Ctrl+C" {
    defer sigint.clear();
    try expectReadLine(&input("ab\x03"), false, .interrupted, "ab");
    try std.testing.expect(sigint.isTriggered());
}

test "readLineFrom cancels on Ctrl+D only when the prompt is empty" {
    try expectReadLine(&input("\x04"), false, .cancelled, "");
    try expectReadLine(&input("ab\x01\x04\r"), false, .submitted, "b");
}

test "readLineFrom moves the cursor with Ctrl+A, Ctrl+B, Ctrl+E, and Ctrl+F" {
    try expectReadLine(&input("bc\x01a\x05d\x02X\x06Y\r"), false, .submitted, "abcXdY");
}

test "readLineFrom kills text with Ctrl+W, Ctrl+K, and Ctrl+U" {
    try expectReadLine(&input("one two three\x17\r"), false, .submitted, "one two ");
    try expectReadLine(&input("abcd\x02\x02\x0b\r"), false, .submitted, "ab");
    try expectReadLine(&input("abcd\x02\x02\x15\r"), false, .submitted, "cd");
}

test "readLineFrom ignores unbound control bytes and inserts a literal @ without mentions" {
    try expectReadLine(&input("@a\x07\r"), false, .submitted, "@a");
}

test "readLineFrom keeps a slash literal when no completion source is attached" {
    try expectReadLine(&input("/help\r"), false, .submitted, "/help");
}

test "readLineFrom keeps a mid-prompt slash literal" {
    try expectReadLine(&input("a/b\r"), false, .submitted, "a/b");
}

test "readLineFrom completes a slash command through the picker" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    const source = slash_picker_completion.Source{ .ctx = null, .list = twoCommands };
    editor.slash = &source;

    // "/" opens the picker, "m" filters to /model, Tab accepts it.
    var s = slash_picker.Script{ .keys = &.{ .{ .char = 'm' }, .tab } };
    slash_picker.script = &s;
    defer slash_picker.script = null;

    var input_source: TestSource = .{ .events = &input("/\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &input_source, false);

    try std.testing.expectEqualStrings("/model ", result.submitted);
}

test "readLineFrom submits when the picker accepts with enter" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    const source = slash_picker_completion.Source{ .ctx = null, .list = twoCommands };
    editor.slash = &source;

    var s = slash_picker.Script{ .keys = &.{ .{ .char = 'q' }, .enter } };
    slash_picker.script = &s;
    defer slash_picker.script = null;

    var input_source: TestSource = .{ .events = &input("/") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &input_source, false);

    try std.testing.expectEqualStrings("/quit", result.submitted);
}

test "readLineFrom submits a typed command the picker does not match" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    const source = slash_picker_completion.Source{ .ctx = null, .list = twoCommands };
    editor.slash = &source;

    const typed_keys = comptime blk: {
        var typed: [14]slash_picker.Key = undefined;
        for ("model example", 0..) |byte, i| typed[i] = .{ .char = byte };
        typed[typed.len - 1] = .enter;
        break :blk typed;
    };
    var s = slash_picker.Script{ .keys = &typed_keys };
    slash_picker.script = &s;
    defer slash_picker.script = null;

    var input_source: TestSource = .{ .events = &input("/") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &input_source, false);

    try std.testing.expectEqualStrings("/model example", result.submitted);
}

test "readLineFrom leaves the prompt empty when the picker is dismissed" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    const source = slash_picker_completion.Source{ .ctx = null, .list = twoCommands };
    editor.slash = &source;

    var s = slash_picker.Script{ .keys = &.{.escape} };
    slash_picker.script = &s;
    defer slash_picker.script = null;

    // "/" opens the picker, Esc closes it, then "/stats" is typed by hand.
    var input_source: TestSource = .{ .events = &input("/\x1b/stats\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &input_source, false);

    try std.testing.expectEqualStrings("/stats", result.submitted);
}

test "readLineFrom inserts a literal slash when the source offers nothing" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    const source = slash_picker_completion.Source{ .ctx = null, .list = noCommands };
    editor.slash = &source;

    var input_source: TestSource = .{ .events = &input("/usr\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &input_source, false);

    try std.testing.expectEqualStrings("/usr", result.submitted);
}

fn twoCommands(_: ?*anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error![]slash_picker_completion.Item {
    const items = try allocator.alloc(slash_picker_completion.Item, 2);
    items[0] = .{ .name = "/quit", .hint = "", .description = "Exit Puny", .kind = .command, .takes_arg = false };
    items[1] = .{ .name = "/model", .hint = "[id]", .description = "Switch", .kind = .command, .takes_arg = true };
    return items;
}

fn noCommands(_: ?*anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error![]slash_picker_completion.Item {
    return allocator.alloc(slash_picker_completion.Item, 0);
}

test "readLineFrom applies CSI arrow keys" {
    try expectReadLine(&input("ac\x1b[Db\r"), false, .submitted, "abc");
    try expectReadLine(&input("one two\x1b[1;5DX\r"), false, .submitted, "one Xtwo");
    try expectReadLine(&input("a\x1b[Ab\r"), false, .submitted, "ab");
}

test "readLineFrom drops parameter bytes beyond the CSI buffer" {
    try expectReadLine(&input("ab\x1b[1;11111111111111111111DX\r"), false, .submitted, "aXb");
}

test "readLineFrom ignores a CSI sequence cut off by a pause" {
    try expectReadLine(&(input("a\x1b[") ++ pause ++ input("b\r")), false, .submitted, "ab");
}

test "readLineFrom applies SS3 keys and ignores a truncated SS3 sequence" {
    try expectReadLine(&input("bc\x1bOHa\r"), false, .submitted, "abc");
    try expectReadLine(&(input("a\x1bO") ++ pause ++ input("b\r")), false, .submitted, "ab");
}

test "readLineFrom applies readline Alt shortcuts" {
    try expectReadLine(&input("one two\x1bbX\r"), false, .submitted, "one Xtwo");
}

test "readLineFrom inserts the byte after Esc when it is not a shortcut" {
    try expectReadLine(&input("a\x1bx\r"), false, .submitted, "ax");
    try expectReadLine(&input("a\x1b\x07\r"), false, .submitted, "a");
}

test "readLineFrom cancels on two separate Esc taps" {
    try expectReadLine(&(input("ab\x1b") ++ pause ++ input("\x1b") ++ pause), false, .cancelled, "ab");
}

test "readLineFrom forgets a first Esc tap when another key follows" {
    try expectReadLine(&(input("\x1b") ++ pause ++ input("a\x1b") ++ pause ++ input("\r")), false, .submitted, "a");
}

test "readLineFrom cancels on a double Esc inside the sequence probe" {
    try expectReadLine(&(input("ab\x1b\x1b") ++ pause), false, .cancelled, "ab");
}

test "readLineFrom treats Esc Esc CSI as the Alt-modified key" {
    try expectReadLine(&input("one two\x1b\x1b[DX\r"), false, .submitted, "one Xtwo");
}

test "readLineFrom cancels on a double Esc followed by a non-CSI byte" {
    try expectReadLine(&input("a\x1b\x1bz\r"), false, .cancelled, "a");
}

test "readLineFrom suspends on Ctrl+Z and reshows the prompt on a fresh line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, 80);
    editor.mentions_enabled = false;
    var source: TestSource = .{ .events = &input("ab\x1ac\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, false);

    try std.testing.expectEqualStrings("abc", result.submitted);
    try std.testing.expectEqual(@as(usize, 1), source.suspends);
    try std.testing.expectEqualStrings("\r\x1b[J> a\r\x1b[J> ab\r\n\r\x1b[J> ab\r\x1b[J> abc", out.written());
}

test "readLineFrom reshows the prompt after Ctrl+Z when the terminal width is unknown" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.init(&line_alloc, &out.writer, null, null);
    editor.mentions_enabled = false;
    var source: TestSource = .{ .events = &input("ac\x02\x1ab\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, false);

    try std.testing.expectEqualStrings("abc", result.submitted);
    try std.testing.expectEqual(@as(usize, 1), source.suspends);
    try std.testing.expectEqualStrings("ac\x1b[1D\r\n> ac\x1b[1D\x1b[1Dabc\x1b[K\x1b[1D\x1b[1C", out.written());
}

test "readLineFrom reshows only the text after Ctrl+Z on a plain prompt" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = line_editor.LineEditor.initWithPrompt(&line_alloc, &out.writer, null, null, "");
    editor.mentions_enabled = false;
    var source: TestSource = .{ .events = &input("ab\x1ac\r") };
    const result = try readLineFrom(allocator, std.testing.io, &editor, &source, false);

    try std.testing.expectEqualStrings("abc", result.submitted);
    try std.testing.expectEqualStrings("ab\r\nabc", out.written());
}

test "the stdin source suspends the job on request" {
    try test_support.expectSuspends(struct {
        fn run() void {
            var stdin: StdinSource = .{};
            stdin.suspendJob();
        }
    }.run);
}
