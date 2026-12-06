const std = @import("std");
const completion = @import("../completion.zig");
const markdown = @import("../markdown/markdown.zig");
const prompt_history = @import("../../prompts/history.zig");
const terminal = @import("../terminal.zig");
const prompts = @import("../../prompts/prompts.zig");
const ansi = @import("../ansi.zig");
const keys = @import("./keys.zig");

/// Line editor state for the raw-mode prompt. Mutations to the buffer redraw
/// the entire input area (all wrapped rows) instead of echoing bytes, so
/// editing works when the prompt spans multiple terminal rows.
pub const LineEditor = struct {
    const PasteBlock = struct { start: usize, end: usize };

    line_alloc: *std.Io.Writer.Allocating,
    stdout_writer: *std.Io.Writer,
    history: ?*prompt_history.History,
    /// Terminal width in columns. When unknown (e.g. piped stdout), the
    /// editor falls back to legacy single-row echo behavior.
    width: ?usize,
    /// Rows from the prompt row down to the row the cursor rests on. With
    /// the cursor at the end this counts an extra row when the text ends
    /// exactly at the right edge, where a forced wrap leaves the cursor on a
    /// fresh continuation row.
    cursor_rows: usize,
    /// Byte offset of the cursor in the buffer, always on a code point
    /// boundary.
    cursor: usize = 0,
    /// When false, `@` is inserted literally instead of opening the file
    /// picker, for plain prompts such as a URL or an API key.
    mentions_enabled: bool = true,
    /// Where the `/` completion list comes from. Null on plain prompts, where
    /// a leading slash is data (a URL path, an API key) rather than a command.
    slash: ?*const completion.Source = null,
    /// Text in front of the input, redrawn with it. Empty for plain prompts
    /// such as a URL or an API key.
    prompt: []const u8,
    paste_blocks: std.ArrayList(PasteBlock) = .empty,
    /// Paste blocks of the draft the history navigation left behind, so the
    /// draft comes back with its multiline pastes still compact and removable
    /// as one unit. Offsets refer to that draft's text, which is restored
    /// verbatim. Historical entries still come back as unblocked text.
    draft_blocks: std.ArrayList(PasteBlock) = .empty,
    /// Length of the draft those blocks belong to, so a stash can never be
    /// applied to text of a different shape.
    draft_len: usize = 0,
    multiline_enabled: bool = false,

    /// The chat prompt's text in front of the input.
    pub const chat_prompt = prompts.prompt_text ++ " ";

    pub fn init(
        line_alloc: *std.Io.Writer.Allocating,
        stdout_writer: *std.Io.Writer,
        history: ?*prompt_history.History,
        width: ?usize,
    ) LineEditor {
        return initWithPrompt(line_alloc, stdout_writer, history, width, chat_prompt);
    }

    /// An editor whose input follows `prompt`, which the caller has already
    /// printed on the cursor's row.
    pub fn initWithPrompt(
        line_alloc: *std.Io.Writer.Allocating,
        stdout_writer: *std.Io.Writer,
        history: ?*prompt_history.History,
        width: ?usize,
        prompt: []const u8,
    ) LineEditor {
        // Terminals narrower than the prompt column cannot host a redraw
        // cursor model; fall back to legacy echo like an unknown width.
        const start_col = markdown.displayWidth(prompt);
        const usable_width = if (width) |w| if (w < start_col) null else w else null;
        return .{
            .line_alloc = line_alloc,
            .stdout_writer = stdout_writer,
            .history = history,
            .width = usable_width,
            .cursor_rows = 1,
            .prompt = prompt,
        };
    }

    pub fn append(self: *LineEditor, byte: u8) !void {
        var single = [1]u8{byte};
        try self.appendSlice(&single);
    }

    /// Inserts a run of bytes (typically one complete UTF-8 code point) at
    /// the cursor and redraws once, so multi-byte input never flashes a
    /// redraw containing an incomplete sequence.
    pub fn appendSlice(self: *LineEditor, bytes: []const u8) !void {
        return self.insertSlice(bytes, true, true);
    }

    /// Inserts paste data without interpreting it as commands or mentions.
    /// Multiline data remains exact in the submission buffer, while its
    /// terminal display is represented by one safe, removable block.
    pub fn appendPaste(self: *LineEditor, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (std.mem.indexOfAny(u8, bytes, "\r\n") == null) return self.insertSlice(bytes, false, true);

        try self.paste_blocks.ensureUnusedCapacity(self.line_alloc.allocator, 1);
        const start = self.cursor;
        const old_prefix_width = try self.prefixWidth();
        try self.insertSlice(bytes, false, false);
        self.paste_blocks.appendAssumeCapacity(.{ .start = start, .end = start + bytes.len });
        std.mem.sort(PasteBlock, self.paste_blocks.items, {}, struct {
            fn lessThan(_: void, a: PasteBlock, b: PasteBlock) bool {
                return a.start < b.start;
            }
        }.lessThan);
        try self.refresh(old_prefix_width);
    }

    fn insertSlice(self: *LineEditor, bytes: []const u8, echo_plain: bool, redraw_after: bool) !void {
        const old_len = self.line_alloc.written().len;
        const old_prefix_width = try self.prefixWidth();
        for (self.paste_blocks.items) |*block| {
            if (block.start >= self.cursor) {
                block.start += bytes.len;
                block.end += bytes.len;
            }
        }
        try self.line_alloc.writer.writeAll(bytes);
        const text = self.line_alloc.written();
        std.mem.copyBackwards(u8, text[self.cursor + bytes.len ..], text[self.cursor..old_len]);
        @memcpy(text[self.cursor..][0..bytes.len], bytes);
        self.cursor += bytes.len;
        std.debug.assert(self.cursor <= text.len);
        const plain_echo = std.mem.indexOfAny(u8, bytes, "\r\n") == null and
            std.mem.indexOfAny(u8, bytes, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0b\x0c\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f") == null;
        if (echo_plain and plain_echo and self.width == null and self.cursor == text.len) {
            try self.stdout_writer.writeAll(bytes);
            try self.stdout_writer.flush();
            return;
        }
        if (redraw_after) try self.refresh(old_prefix_width);
    }

    pub fn deinit(self: *LineEditor) void {
        self.paste_blocks.deinit(self.line_alloc.allocator);
        self.draft_blocks.deinit(self.line_alloc.allocator);
    }

    /// Deletes the code point before the cursor.
    pub fn backspace(self: *LineEditor) !void {
        if (self.cursor == 0) return;
        try self.deleteRange(self.cursor - self.backspaceLen(self.line_alloc.written()[0..self.cursor]), self.cursor);
    }

    /// Deletes the code point under the cursor.
    pub fn deleteForward(self: *LineEditor) !void {
        try self.deleteRange(self.cursor, self.nextCodePointEnd(self.line_alloc.written(), self.cursor));
    }

    /// Deletes back to the start of the word before the cursor.
    pub fn deleteWordBackward(self: *LineEditor) !void {
        try self.deleteRange(prevWordStart(self.line_alloc.written(), self.cursor), self.cursor);
    }

    /// Deletes back to the previous whitespace, like Ctrl+W in a Unix shell.
    pub fn deleteWhitespaceWordBackward(self: *LineEditor) !void {
        const text = self.line_alloc.written();
        var start = self.cursor;
        while (start > 0 and std.ascii.isWhitespace(text[start - 1])) start -= 1;
        while (start > 0 and !std.ascii.isWhitespace(text[start - 1])) start -= 1;
        try self.deleteRange(start, self.cursor);
    }

    /// Deletes up to the end of the word after the cursor.
    pub fn deleteWordForward(self: *LineEditor) !void {
        try self.deleteRange(self.cursor, nextWordEnd(self.line_alloc.written(), self.cursor));
    }

    /// Deletes everything before the cursor.
    pub fn killToStart(self: *LineEditor) !void {
        try self.deleteRange(0, self.cursor);
    }

    /// Deletes everything from the cursor to the end of the line.
    pub fn killToEnd(self: *LineEditor) !void {
        try self.deleteRange(self.cursor, self.line_alloc.written().len);
    }

    /// Removes `text[start..end]`, leaves the cursor at `start`, and redraws.
    fn deleteRange(self: *LineEditor, requested_start: usize, requested_end: usize) !void {
        std.debug.assert(requested_start <= requested_end);
        std.debug.assert(requested_end <= self.line_alloc.written().len);
        if (requested_start == requested_end) return;
        var expanded_start = requested_start;
        var expanded_end = requested_end;
        for (self.paste_blocks.items) |block| {
            if (expanded_start < block.end and expanded_end > block.start) {
                expanded_start = @min(expanded_start, block.start);
                expanded_end = @max(expanded_end, block.end);
            }
        }
        const text = self.line_alloc.written();
        const start = expanded_start;
        const end = expanded_end;
        const deleted_width = unknownWidth(text[start..end]);
        const at_end = self.cursor == end and end == text.len;
        const deletes_block = for (self.paste_blocks.items) |block| {
            if (start <= block.start and end >= block.end) break true;
        } else false;
        const old_prefix_width = try self.prefixWidth();
        var block_index: usize = 0;
        while (block_index < self.paste_blocks.items.len) {
            const block = &self.paste_blocks.items[block_index];
            if (block.start >= start and block.end <= end) {
                _ = self.paste_blocks.orderedRemove(block_index);
            } else {
                if (block.start >= end) {
                    block.start -= end - start;
                    block.end -= end - start;
                }
                block_index += 1;
            }
        }
        std.mem.copyForwards(u8, text[start..], text[end..]);
        self.line_alloc.shrinkRetainingCapacity(text.len - (end - start));
        self.cursor = start;
        if (self.width == null and at_end and !deletes_block) {
            // Erase every column the deleted code points occupied.
            for (0..deleted_width) |_| try self.stdout_writer.writeAll(terminal.backspace_echo);
            try self.stdout_writer.flush();
            return;
        }
        try self.refresh(old_prefix_width);
    }

    /// True when `pos` is covered by a paste block, which stands in for a
    /// multi-character run and is always edited as one unit.
    fn pasteBlockAt(self: *const LineEditor, pos: usize) ?usize {
        for (self.paste_blocks.items, 0..) |block, index| {
            if (pos >= block.start and pos < block.end) return index;
        }
        return null;
    }

    /// True when the adjacent bytes `first` and `first + 1` belong to the same
    /// deletion unit. A CRLF pair that straddles a paste-block boundary is not
    /// one unit, so deleting it never reaches outside the byte it targets.
    fn joinable(self: *const LineEditor, first: usize) bool {
        return self.pasteBlockAt(first) == self.pasteBlockAt(first + 1);
    }

    /// Bytes to remove from the end of `text` so that a complete UTF-8 code
    /// point is deleted: walks back over continuation bytes and removes them
    /// together with the preceding lead byte. A CRLF pair counts as one unit
    /// only when both bytes belong to the same paste block or to unblocked
    /// text. Falls back to a single byte when the trailing byte is not a valid
    /// lead byte.
    fn backspaceLen(self: *const LineEditor, text: []const u8) usize {
        if (text.len >= 2 and text[text.len - 2] == '\r' and text[text.len - 1] == '\n' and
            self.joinable(text.len - 2)) return 2;
        var n: usize = 1;
        while (n < text.len and text[text.len - n] & 0xC0 == 0x80) n += 1;
        return n;
    }

    /// Offset just past the code point starting at `pos`, skipping any
    /// continuation bytes so the cursor never splits a UTF-8 sequence. A CRLF
    /// pair is one unit only when both bytes share a paste-block state.
    fn nextCodePointEnd(self: *const LineEditor, text: []const u8, pos: usize) usize {
        if (pos >= text.len) return text.len;
        if (text[pos] == '\r' and pos + 1 < text.len and text[pos + 1] == '\n' and
            self.joinable(pos)) return pos + 2;
        var end = pos + 1;
        while (end < text.len and text[end] & 0xC0 == 0x80) end += 1;
        return end;
    }

    pub fn historyPrevious(self: *LineEditor) !void {
        const h = self.history orelse return;
        const current = self.line_alloc.written();
        const leaving_draft = h.currentDraft() == null;
        const entry = h.previous(current);
        if (leaving_draft and entry != null) self.stashDraftBlocks();
        const replacement = entry orelse h.currentDraft() orelse return;
        try self.replace(replacement, entry == null);
    }

    pub fn historyNext(self: *LineEditor) !void {
        const h = self.history orelse return;
        const entry = h.next();
        const replacement = entry orelse h.currentDraft() orelse return;
        try self.replace(replacement, entry == null);
    }

    /// Remembers the draft's paste blocks before history navigation replaces
    /// it, so going back down to the draft shows its multiline pastes as the
    /// same compact, whole-block deletion units.
    fn stashDraftBlocks(self: *LineEditor) void {
        self.draft_blocks.clearRetainingCapacity();
        self.draft_len = self.line_alloc.written().len;
        self.draft_blocks.appendSlice(self.line_alloc.allocator, self.paste_blocks.items) catch {
            // Losing the metadata only costs the compaction, not the text, so
            // a full allocation failure must not abort navigation.
            self.draft_blocks.clearRetainingCapacity();
        };
    }

    /// Applies a decoded editing key.
    pub fn handleKey(self: *LineEditor, key: keys.Key) !void {
        switch (key) {
            .up => try self.historyPrevious(),
            .down => try self.historyNext(),
            .left => try self.moveLeft(),
            .right => try self.moveRight(),
            .word_left => try self.moveWordLeft(),
            .word_right => try self.moveWordRight(),
            .home => try self.moveHome(),
            .end => try self.moveEnd(),
            .delete => try self.deleteForward(),
            .delete_word_forward => try self.deleteWordForward(),
            .delete_word_backward => try self.deleteWordBackward(),
            .unknown => {},
        }
    }

    /// Moves the cursor one code point to the left.
    pub fn moveLeft(self: *LineEditor) !void {
        if (self.cursor == 0) return;
        for (self.paste_blocks.items) |block| {
            if (self.cursor > block.start and self.cursor <= block.end) return self.moveTo(block.start);
        }
        try self.moveTo(self.cursor - self.backspaceLen(self.line_alloc.written()[0..self.cursor]));
    }

    /// Moves the cursor one code point to the right.
    pub fn moveRight(self: *LineEditor) !void {
        for (self.paste_blocks.items) |block| {
            if (self.cursor >= block.start and self.cursor < block.end) return self.moveTo(block.end);
        }
        try self.moveTo(self.nextCodePointEnd(self.line_alloc.written(), self.cursor));
    }

    pub fn moveHome(self: *LineEditor) !void {
        try self.moveTo(0);
    }

    pub fn moveEnd(self: *LineEditor) !void {
        try self.moveTo(self.line_alloc.written().len);
    }

    /// Moves the cursor to the start of the word before it.
    pub fn moveWordLeft(self: *LineEditor) !void {
        try self.moveTo(prevWordStart(self.line_alloc.written(), self.cursor));
    }

    /// Moves the cursor to the end of the word after it.
    pub fn moveWordRight(self: *LineEditor) !void {
        try self.moveTo(nextWordEnd(self.line_alloc.written(), self.cursor));
    }

    fn moveTo(self: *LineEditor, requested_pos: usize) !void {
        var pos = requested_pos;
        std.debug.assert(pos <= self.line_alloc.written().len);
        for (self.paste_blocks.items) |block| {
            if (pos > block.start and pos < block.end) {
                pos = if (pos < self.cursor) block.start else block.end;
                break;
            }
        }
        if (pos == self.cursor) return;
        if (self.width != null) {
            self.cursor = pos;
            return self.redraw();
        }
        const old_prefix_width = try self.prefixWidth();
        self.cursor = pos;
        const new_prefix_width = try self.prefixWidth();
        if (new_prefix_width < old_prefix_width) {
            try self.stdout_writer.print(terminal.cursor_left, .{old_prefix_width - new_prefix_width});
        } else if (new_prefix_width > old_prefix_width) {
            try self.stdout_writer.print(terminal.cursor_right, .{new_prefix_width - old_prefix_width});
        }
        try self.stdout_writer.flush();
    }

    /// Display width of the text before the cursor.
    fn prefixWidth(self: *LineEditor) !usize {
        std.debug.assert(self.cursor <= self.line_alloc.written().len);
        var display = try self.displayText();
        defer display.text.deinit();
        return textWidth(display.text.written()[0..display.cursor]);
    }

    /// Shows the buffer after an edit. Without a known width there is no
    /// prompt to redraw from, so the single-row fallback steps back over the
    /// `old_prefix_width` columns before the old cursor, rewrites the text,
    /// and steps back over the tail to the new cursor.
    fn refresh(self: *LineEditor, old_prefix_width: usize) !void {
        if (self.width != null) return self.redraw();
        var display = try self.displayText();
        defer display.text.deinit();
        const text = display.text.written();
        if (old_prefix_width > 0) try self.stdout_writer.print(terminal.cursor_left, .{old_prefix_width});
        try self.stdout_writer.writeAll(text);
        try self.stdout_writer.writeAll(terminal.clear_to_end_of_line);
        const tail_width = textWidth(text[display.cursor..]);
        if (tail_width > 0) try self.stdout_writer.print(terminal.cursor_left, .{tail_width});
        try self.stdout_writer.flush();
    }

    /// Replaces the buffer from history navigation. `restore_draft` puts back
    /// the paste blocks stashed when the draft was left, so a multiline paste
    /// in the draft stays one compact block. Historical entries always come
    /// back as plain unblocked text.
    fn replace(self: *LineEditor, text: []const u8, restore_draft: bool) !void {
        self.paste_blocks.clearRetainingCapacity();
        if (restore_draft) self.restoreDraftBlocks(text);
        self.line_alloc.clearRetainingCapacity();
        try self.line_alloc.writer.writeAll(text);
        self.cursor = text.len;
        if (self.width == null) {
            var display = try self.displayText();
            defer display.text.deinit();
            try self.stdout_writer.writeAll(terminal.move_to_line_start);
            try self.stdout_writer.writeAll(terminal.clear_to_end_of_line);
            try self.stdout_writer.print("{s}{s}", .{ self.prompt, display.text.written() });
            try self.stdout_writer.flush();
            return;
        }
        try self.redraw();
    }

    /// Copies the stashed draft blocks back, keeping only the ones that still
    /// fit the restored text so a stale stash can never make the editor index
    /// outside the buffer.
    fn restoreDraftBlocks(self: *LineEditor, text: []const u8) void {
        defer {
            self.draft_blocks.clearRetainingCapacity();
            self.draft_len = 0;
        }
        if (text.len != self.draft_len) return;
        for (self.draft_blocks.items) |block| {
            if (block.end > text.len or block.start >= block.end) continue;
            self.paste_blocks.append(self.line_alloc.allocator, block) catch return;
        }
    }

    /// Moves the terminal cursor down to the last row the input occupies
    /// without moving the edit cursor, so an overlay drawn below the cursor
    /// (like the file picker) clears the whole wrapped prompt.
    pub fn parkAtInputEnd(self: *LineEditor) !void {
        const width = self.width orelse return;
        var display = try self.displayText();
        defer display.text.deinit();
        const start_col = markdown.displayWidth(self.prompt);
        const info = rowsNeeded(start_col, width, display.text.written());
        const end_rows = info.rows + @intFromBool(info.ends_at_edge);
        if (end_rows <= self.cursor_rows) return;
        try self.stdout_writer.print(terminal.cursor_down, .{end_rows - self.cursor_rows});
        try self.stdout_writer.flush();
        self.cursor_rows = end_rows;
    }

    /// Ends the input's last row so whatever prints while the prompt is
    /// away, like the shell's job-control messages after Ctrl+Z, starts on a
    /// fresh line.
    pub fn leave(self: *LineEditor) !void {
        try self.parkAtInputEnd();
        try self.stdout_writer.writeAll("\r\n");
        try self.stdout_writer.flush();
    }

    /// Reprints the prompt and buffer from the current row after `leave`.
    pub fn reshow(self: *LineEditor) !void {
        if (self.width != null) {
            self.cursor_rows = 1;
            return self.redraw();
        }
        var display = try self.displayText();
        defer display.text.deinit();
        const text = display.text.written();
        try self.stdout_writer.writeAll(self.prompt);
        try self.stdout_writer.writeAll(text);
        const tail_width = textWidth(text[display.cursor..]);
        if (tail_width > 0) try self.stdout_writer.print(terminal.cursor_left, .{tail_width});
        try self.stdout_writer.flush();
    }

    /// Clears every row the input currently occupies and reprints the prompt
    /// and buffer, then moves the terminal cursor back to the edit cursor
    /// when it is not at the end of the text.
    pub fn redraw(self: *LineEditor) !void {
        const width = self.width orelse return;
        var display = try self.displayText();
        defer display.text.deinit();
        try self.stdout_writer.writeByte('\r');
        if (self.cursor_rows > 1) {
            try self.stdout_writer.print(terminal.cursor_up, .{self.cursor_rows - 1});
        }
        try self.stdout_writer.writeAll(terminal.erase_display);
        try self.stdout_writer.writeAll(self.prompt);
        try writeMentionHighlighted(self.stdout_writer, display.text.written());

        const text = display.text.written();
        const start_col = markdown.displayWidth(self.prompt);
        const info = rowsNeeded(start_col, width, text);
        if (info.ends_at_edge) {
            // Force the auto-wrap with a space so the cursor never rests in
            // the terminal's pending-wrap state. Some terminals cancel the
            // pending wrap when they receive a carriage return instead of
            // materializing it, which would make the next cursor-up move one
            // row too far and erase the line above the prompt.
            try self.stdout_writer.writeByte(' ');
        }
        const end_rows = info.rows + @intFromBool(info.ends_at_edge);
        if (display.cursor == text.len) {
            self.cursor_rows = end_rows;
        } else {
            // A prefix ending at the edge puts the cursor at the start of the
            // next row, where the following code point is drawn.
            const prefix = rowsNeeded(start_col, width, text[0..display.cursor]);
            const cursor_rows = prefix.rows + @intFromBool(prefix.ends_at_edge);
            const col = if (prefix.ends_at_edge) 0 else prefix.col;
            if (end_rows > cursor_rows) {
                try self.stdout_writer.print(terminal.cursor_up, .{end_rows - cursor_rows});
            }
            try self.stdout_writer.print(terminal.cursor_to_column, .{col + 1});
            self.cursor_rows = cursor_rows;
        }
        try self.stdout_writer.flush();
    }

    const DisplayText = struct {
        text: std.Io.Writer.Allocating,
        cursor: usize,
    };

    fn displayText(self: *LineEditor) !DisplayText {
        var display = std.Io.Writer.Allocating.init(self.line_alloc.allocator);
        errdefer display.deinit();
        const source = self.line_alloc.written();
        var source_index: usize = 0;
        var cursor: ?usize = if (self.cursor == 0) 0 else null;
        var block_index: usize = 0;
        while (source_index < source.len) {
            if (self.cursor == source_index) cursor = display.written().len;
            if (block_index < self.paste_blocks.items.len and self.paste_blocks.items[block_index].start == source_index) {
                const block = self.paste_blocks.items[block_index];
                const lines = countLines(source[block.start..block.end]);
                try display.writer.print("[pasted {d} lines]", .{lines});
                source_index = block.end;
                if (self.cursor == source_index) cursor = display.written().len;
                block_index += 1;
                continue;
            }
            const byte = source[source_index];
            // A CRLF pair is one rendered unit only when both bytes share a
            // paste-block state; when the newline begins a paste block the
            // carriage return stands alone and the block renders next.
            if (byte == '\r' and source_index + 1 < source.len and source[source_index + 1] == '\n' and
                self.joinable(source_index))
            {
                if (self.cursor == source_index + 1) cursor = display.written().len;
                try display.writer.writeAll(if (self.width != null) "\r\n" else "↵");
                source_index += 2;
                if (self.cursor == source_index) cursor = display.written().len;
            } else if (byte == '\n') {
                try display.writer.writeAll(if (self.width != null) "\r\n" else "↵");
                source_index += 1;
            } else if (byte == '\r') {
                try display.writer.writeAll("␍");
                source_index += 1;
            } else if (byte < 0x20 or byte == 0x7f) {
                try display.writer.writeAll("�");
                source_index += 1;
            } else {
                try display.writer.writeByte(byte);
                source_index += 1;
            }
        }
        if (cursor == null) cursor = display.written().len;
        return .{ .text = display, .cursor = cursor.? };
    }
};

fn countLines(text: []const u8) usize {
    var lines: usize = 1;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            lines += 1;
            i += 2;
        } else if (text[i] == '\r' or text[i] == '\n') {
            lines += 1;
            i += 1;
        } else {
            i += 1;
        }
    }
    return lines;
}

pub const RowsInfo = struct {
    /// Physical terminal rows the input area occupies.
    rows: usize,
    /// True when the text ends exactly at the right edge of the terminal,
    /// leaving the cursor in the pending-wrap state.
    ends_at_edge: bool,
    /// Zero-based column just past the last code point on the final row.
    col: usize,
};

/// Word characters for word-wise motion and deletion: ASCII letters, digits,
/// and `_`, plus every non-ASCII byte so a word never splits a UTF-8 sequence.
fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

/// Start of the word before `pos`, skipping any separators first.
fn prevWordStart(text: []const u8, pos: usize) usize {
    var i = pos;
    while (i > 0 and !isWordByte(text[i - 1])) i -= 1;
    while (i > 0 and isWordByte(text[i - 1])) i -= 1;
    return i;
}

/// End of the word after `pos`, skipping any separators first.
fn nextWordEnd(text: []const u8, pos: usize) usize {
    var i = pos;
    while (i < text.len and !isWordByte(text[i])) i += 1;
    while (i < text.len and isWordByte(text[i])) i += 1;
    return i;
}

/// Display width and byte length of the code point starting at `text[i]`.
/// Invalid or truncated UTF-8 renders as a single replacement column.
fn codePointAt(text: []const u8, i: usize) struct { len: usize, width: usize } {
    const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    if (seq_len == 1 or i + seq_len > text.len) return .{ .len = 1, .width = 1 };
    const cp = std.unicode.utf8Decode(text[i..][0..seq_len]) catch return .{ .len = 1, .width = 1 };
    return .{ .len = seq_len, .width = markdown.codePointWidth(cp) };
}

/// Total display width of `text` on a single row.
fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const cp = codePointAt(text, i);
        width += cp.width;
        i += cp.len;
    }
    return width;
}

fn unknownWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            width += 1;
            i += 2;
        } else if (text[i] == '\r' or text[i] == '\n' or text[i] < 0x20 or text[i] == 0x7f) {
            width += 1;
            i += 1;
        } else {
            const cp = codePointAt(text, i);
            width += cp.width;
            i += cp.len;
        }
    }
    return width;
}

/// Computes how many terminal rows `text` occupies when it starts at
/// `start_col` (the column after the prompt) on a terminal `width` columns
/// wide. Wide code points that do not fit on the current row wrap to the
/// next one, mirroring terminal auto-wrap.
pub fn rowsNeeded(start_col: usize, width: usize, text: []const u8) RowsInfo {
    var col = start_col;
    var rows: usize = 1;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            rows += 1;
            col = 0;
            i += 2;
            continue;
        }
        if (text[i] == '\n') {
            rows += 1;
            col = 0;
            i += 1;
            continue;
        }
        const cp = codePointAt(text, i);
        if (col + cp.width > width) {
            rows += 1;
            col = cp.width;
        } else {
            col += cp.width;
        }
        i += cp.len;
    }
    return .{ .rows = rows, .ends_at_edge = col == width, .col = col };
}

/// Returns true when typing `byte` at the current prompt should open the slash
/// completion picker: only a `/` on an otherwise empty prompt, because
/// `parse` reads a slash as a command only at the very start of the line.
pub fn isSlashTrigger(byte: u8, line: []const u8) bool {
    return byte == '/' and line.len == 0;
}

/// Writes `text` to `writer`, wrapping attached-file mentions in the
/// mention color so they stand out in the prompt. A mention is an `@` at the
/// start of the line or after whitespace, running through the following
/// non-whitespace bytes.
fn writeMentionHighlighted(writer: *std.Io.Writer, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const at_mention = text[i] == '@' and (i == 0 or std.ascii.isWhitespace(text[i - 1]));
        if (at_mention) {
            try writer.writeAll(ansi.green);
            try writer.writeByte('@');
            i += 1;
            while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {
                try writer.writeByte(text[i]);
            }
            try writer.writeAll(ansi.reset);
        } else {
            try writer.writeByte(text[i]);
            i += 1;
        }
    }
}

test "editor append without width echoes the byte" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();

    var editor = LineEditor.init(&line_alloc, &output.writer, null, null);
    try editor.append('a');
    try editor.append('b');

    try std.testing.expectEqualStrings("ab", line_alloc.written());
    try std.testing.expectEqualStrings("ab", output.written());
}

test "editor backspace without width erases with backspace echo" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();

    var editor = LineEditor.init(&line_alloc, &output.writer, null, null);
    try editor.append('x');
    output.clearRetainingCapacity();

    try editor.backspace();
    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("\x08 \x08", output.written());
}

test "rowsNeeded empty text occupies one row" {
    const info = rowsNeeded(2, 10, "");
    try std.testing.expectEqual(@as(usize, 1), info.rows);
    try std.testing.expect(!info.ends_at_edge);
}

test "rowsNeeded short text fits on one row" {
    const info = rowsNeeded(2, 10, "hello");
    try std.testing.expectEqual(@as(usize, 1), info.rows);
    try std.testing.expect(!info.ends_at_edge);
}

test "rowsNeeded text ending exactly at the right edge flags pending wrap" {
    const info = rowsNeeded(2, 10, "abcdefgh");
    try std.testing.expectEqual(@as(usize, 1), info.rows);
    try std.testing.expect(info.ends_at_edge);
}

test "rowsNeeded text wraps to a second row" {
    const info = rowsNeeded(2, 10, "abcdefghi");
    try std.testing.expectEqual(@as(usize, 2), info.rows);
    try std.testing.expect(!info.ends_at_edge);
}

test "rowsNeeded multi-row text ending exactly at the right edge" {
    const info = rowsNeeded(2, 10, "abcdefghijklmnopqr");
    try std.testing.expectEqual(@as(usize, 2), info.rows);
    try std.testing.expect(info.ends_at_edge);
}

test "rowsNeeded wide code point straddling the boundary wraps" {
    const info = rowsNeeded(2, 10, "abcdefg😀");
    try std.testing.expectEqual(@as(usize, 2), info.rows);
    try std.testing.expect(!info.ends_at_edge);
}

test "rowsNeeded wide code point filling the row exactly flags pending wrap" {
    const info = rowsNeeded(2, 10, "abcdef😀");
    try std.testing.expectEqual(@as(usize, 1), info.rows);
    try std.testing.expect(info.ends_at_edge);
}

test "rowsNeeded starts a new physical row after LF and CRLF" {
    const lf = rowsNeeded(2, 10, "first\nsecond");
    try std.testing.expectEqual(@as(usize, 2), lf.rows);
    try std.testing.expectEqual(@as(usize, 6), lf.col);

    const crlf = rowsNeeded(2, 10, "first\r\nsecond");
    try std.testing.expectEqual(@as(usize, 2), crlf.rows);
    try std.testing.expectEqual(@as(usize, 6), crlf.col);
}

test "textWidth counts an incomplete lead byte as one column without swallowing the next byte" {
    try std.testing.expectEqual(@as(usize, 2), textWidth("\xC3b"));
}

test "rowsNeeded wraps at the right column around an incomplete lead byte" {
    const info = rowsNeeded(2, 10, "abcdefg\xC3b");
    try std.testing.expectEqual(@as(usize, 2), info.rows);
    try std.testing.expectEqual(@as(usize, 1), info.col);
}

test "editor append redraws the prompt and buffer on one row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.append('a');
    out.clearRetainingCapacity();
    try editor.append('b');

    try std.testing.expectEqualStrings("ab", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> ab", out.written());
}

test "editor append past the right edge redraws both rows" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abcdefgh") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.append('i');

    try std.testing.expectEqualStrings("abcdefghi", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghi", out.written());
}

test "editor backspace erases the last char and redraws one row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abc") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("ab", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> ab", out.written());
}

test "editor backspace from the second row clears both rows" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abcdefghi") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("abcdefgh", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefgh ", out.written());
}

test "editor backspace keeps deleting across the wrap boundary" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abcdefgh") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("abcdefg", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefg", out.written());
}

test "editor with its own prompt redraws it when backspacing back onto one row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    // "Your answer: " takes 13 of 20 columns, so 8 characters wrap.
    var editor = LineEditor.initWithPrompt(&line_alloc, &out.writer, null, 20, "Your answer: ");
    for ("abcdefgh") |ch| try editor.append(ch);
    try editor.backspace();
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("abcdef", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[JYour answer: abcdef", out.written());
}

test "editor backspace is a no-op on an empty buffer" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.backspace();

    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("", out.written());
}

test "editor backspace deletes a complete two-byte code point" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try editor.append(0xC3);
    try editor.append(0xA9);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("\x08 \x08", out.written());
}

test "editor backspace deletes a complete three-byte code point" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    for ([_]u8{ 0xE4, 0xB8, 0xAD }) |byte| try editor.append(byte);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("\x08 \x08\x08 \x08", out.written());
}

test "editor backspace removes only the incomplete lead byte" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try editor.append(0xC3);
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("\x08 \x08", out.written());
}

test "editor backspace redraws after deleting a wide code point" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("ab中");
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("ab", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> ab", out.written());
}

test "editor appendSlice redraws once for multi-byte input" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("é");
    out.clearRetainingCapacity();
    try editor.appendSlice("中");

    try std.testing.expectEqualStrings("é中", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> é中", out.written());
}

test "editor init ignores widths narrower than the prompt column" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 1);
    try editor.append('a');

    try std.testing.expectEqualStrings("a", line_alloc.written());
    try std.testing.expectEqualStrings("a", out.written());
}

test "editor historyPrevious replaces the buffer and clears wrapped rows" {
    const allocator = std.testing.allocator;
    var history = prompt_history.History.init(allocator, "");
    defer history.deinit();
    try history.add("short");

    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 10);
    for ("abcdefghi") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.historyPrevious();

    try std.testing.expectEqualStrings("short", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> short", out.written());
}

test "editor historyNext restores the draft and clears wrapped rows" {
    const allocator = std.testing.allocator;
    var history = prompt_history.History.init(allocator, "");
    defer history.deinit();
    try history.add("first");

    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 10);
    for ("abcdefgh") |ch| try editor.append(ch);
    try editor.historyPrevious();
    out.clearRetainingCapacity();
    try editor.historyNext();

    try std.testing.expectEqualStrings("abcdefgh", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> abcdefgh ", out.written());
}

test "editor renders manually inserted newlines as physical rows and edits across them" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendSlice("first\nsecond");
    try std.testing.expectEqual(@as(usize, 2), editor.cursor_rows);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "first\r\nsecond") != null);

    try editor.moveHome();
    for (0..5) |_| try editor.moveRight();
    try editor.moveRight();
    try editor.backspace();
    try std.testing.expectEqualStrings("firstsecond", line_alloc.written());
}

test "editor displays newlines safely when terminal width is unknown" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    defer editor.deinit();

    try editor.appendSlice("first\nsecond");

    try std.testing.expectEqualStrings("first\nsecond", line_alloc.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "first↵second") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "first\nsecond") == null);
}

test "editor backspace keeps unknown-width CRLF display aligned" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    defer editor.deinit();

    try editor.appendSlice("a\r\n");
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("a", line_alloc.written());
    try std.testing.expectEqualStrings(terminal.backspace_echo, out.written());
}

test "editor forces the wrap when text ends exactly at the right edge" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abcdefg") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try editor.append('h');

    try std.testing.expectEqualStrings("abcdefgh", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> abcdefgh ", out.written());
}

test "editor growth never moves the cursor above the prompt" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    const text = "abcdefghijklmnopqrstuvwxyz";
    // Expected cursor-up rows per append and which appends end at the edge.
    // Derived by hand: width 10, prompt "> " (start col 2) fills row 1 after
    // 8 chars and row 2 after 18 chars.
    const up_rows = [_]usize{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2 };
    for (text, 0..) |ch, i| {
        out.clearRetainingCapacity();
        try editor.append(ch);

        var expected: std.Io.Writer.Allocating = .init(allocator);
        defer expected.deinit();
        try expected.writer.writeByte('\r');
        if (up_rows[i] > 0) {
            try expected.writer.print("\x1b[{d}A", .{up_rows[i]});
        }
        try expected.writer.writeAll("\x1b[J> ");
        try expected.writer.writeAll(text[0 .. i + 1]);
        const char_count = i + 1;
        if (char_count == 8 or char_count == 18) {
            try expected.writer.writeByte(' ');
        }
        try std.testing.expectEqualStrings(expected.written(), out.written());
    }
}

test "editor history navigation without width uses single-row redraw" {
    const allocator = std.testing.allocator;
    var history = prompt_history.History.init(allocator, "");
    defer history.deinit();
    try history.add("first");

    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, &history, null);
    try editor.historyPrevious();

    try std.testing.expectEqualStrings("first", line_alloc.written());
    try std.testing.expectEqualStrings(
        terminal.move_to_line_start ++ terminal.clear_to_end_of_line ++ "> first",
        out.written(),
    );
}

test "writeMentionHighlighted leaves plain text unchanged" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "hello world");
    try std.testing.expectEqualStrings("hello world", out.written());
}

test "writeMentionHighlighted wraps an @mention in green" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "@src/main.zig");
    try std.testing.expectEqualStrings("\x1b[32m@src/main.zig\x1b[0m", out.written());
}

test "writeMentionHighlighted highlights mentions after prose" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "read @src/main.zig now");
    try std.testing.expectEqualStrings("read \x1b[32m@src/main.zig\x1b[0m now", out.written());
}

test "writeMentionHighlighted highlights every mention" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "@a.zig @b.zig");
    try std.testing.expectEqualStrings("\x1b[32m@a.zig\x1b[0m \x1b[32m@b.zig\x1b[0m", out.written());
}

test "writeMentionHighlighted ignores mid-word at signs" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "user@example.com a@b");
    try std.testing.expectEqualStrings("user@example.com a@b", out.written());
}

test "writeMentionHighlighted stops the mention at whitespace" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "@path with space");
    try std.testing.expectEqualStrings("\x1b[32m@path\x1b[0m with space", out.written());
}

test "writeMentionHighlighted handles a trailing at sign" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeMentionHighlighted(&out.writer, "@");
    try std.testing.expectEqualStrings("\x1b[32m@\x1b[0m", out.written());
}

test "editor offers slash completion only when a source is attached" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    try std.testing.expect(editor.slash == null);

    const source = completion.Source{ .ctx = null, .list = listWorks };
    editor.slash = &source;
    try std.testing.expect(editor.slash != null);
}

fn listWorks(_: ?*anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error![]completion.Item {
    return allocator.alloc(completion.Item, 0);
}

test "isSlashTrigger accepts only a bare slash on an empty prompt" {
    try std.testing.expect(isSlashTrigger('/', ""));
    // A slash anywhere after the first character is ordinary text, because
    // `parse` only reads a leading slash as a command.
    try std.testing.expect(!isSlashTrigger('/', "a"));
    try std.testing.expect(!isSlashTrigger('/', "/"));
    try std.testing.expect(!isSlashTrigger('m', ""));
}

test "multiline paste stays exact and is rendered as a safe compact block" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendSlice("before ");
    try editor.appendPaste("first\r\nsecond\n");
    try editor.appendSlice(" after");

    try std.testing.expectEqualStrings("before first\r\nsecond\n after", line_alloc.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[pasted 3 lines]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "first\r\nsecond") == null);
}

test "multiline paste is one cursor and deletion unit and accepts multiple blocks" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendPaste("one\ntwo");
    try editor.appendSlice(" middle ");
    try editor.appendPaste("three\nfour");
    try std.testing.expectEqual(@as(usize, 2), editor.paste_blocks.items.len);
    try editor.moveWordLeft();
    try std.testing.expectEqual(editor.paste_blocks.items[1].start, editor.cursor);
    try editor.moveWordRight();
    try std.testing.expectEqual(editor.paste_blocks.items[1].end, editor.cursor);
    try editor.backspace();

    try std.testing.expectEqualStrings("one\ntwo middle ", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);
    try editor.moveHome();
    try editor.deleteForward();
    try std.testing.expectEqualStrings(" middle ", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);
}

test "multiline paste inserted at the cursor keeps surrounding text editable" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendSlice("ac");
    try editor.moveLeft();
    try editor.appendPaste("one\ntwo");
    try editor.appendSlice("b");
    try std.testing.expectEqualStrings("aone\ntwobc", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 8), editor.paste_blocks.items[0].end);
}

test "multiline paste blocks stay ordered when inserted before an existing block" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendPaste("old\nblock");
    try editor.moveHome();
    try editor.appendPaste("new\nblock");

    try std.testing.expectEqualStrings("new\nblockold\nblock", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items[0].start);
    try std.testing.expectEqual(@as(usize, 9), editor.paste_blocks.items[0].end);
    try std.testing.expectEqual(@as(usize, 9), editor.paste_blocks.items[1].start);
}

test "history replacement restores multiline text as editable unblocked text" {
    var history = prompt_history.History.init(std.testing.allocator, "");
    defer history.deinit();
    try history.add("first\nsecond");

    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 80);
    defer editor.deinit();

    try editor.appendPaste("temporary\npaste");
    try editor.historyPrevious();
    try std.testing.expectEqualStrings("first\nsecond", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);
    try editor.backspace();
    try std.testing.expectEqualStrings("first\nsecon", line_alloc.written());
}

test "history navigation brings the draft back with its paste blocks intact" {
    var history = prompt_history.History.init(std.testing.allocator, "");
    defer history.deinit();
    try history.add("earlier");

    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 80);
    defer editor.deinit();

    try editor.appendSlice("draft ");
    try editor.appendPaste("one\ntwo");
    const draft_len = line_alloc.written().len;
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);

    try editor.historyPrevious();
    try std.testing.expectEqualStrings("earlier", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);

    try editor.historyNext();
    try std.testing.expectEqualStrings("draft one\ntwo", line_alloc.written());
    try std.testing.expectEqual(draft_len, line_alloc.written().len);
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);
    try std.testing.expectEqual(@as(usize, "draft ".len), editor.paste_blocks.items[0].start);
    try std.testing.expectEqual(draft_len, editor.paste_blocks.items[0].end);

    // The restored block still deletes as one unit and stays compact.
    try editor.backspace();
    try std.testing.expectEqualStrings("draft ", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);
}

test "history entries come back as unblocked text after a draft with a paste" {
    var history = prompt_history.History.init(std.testing.allocator, "");
    defer history.deinit();
    try history.add("first\r\nsecond");
    try history.add("later");

    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 80);
    defer editor.deinit();

    try editor.appendPaste("draft\npaste");
    try editor.historyPrevious();
    try editor.historyPrevious();
    try std.testing.expectEqualStrings("first\r\nsecond", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);
}

test "backspace keeps a carriage return whose CRLF partner starts a paste block" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    // The \r is typed text; the block begins at the \n, so the pair is not
    // one deletion unit and only the block's newline goes.
    try editor.appendSlice("a\r");
    try editor.appendPaste("\n");
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);

    try editor.backspace();

    try std.testing.expectEqualStrings("a\r", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 0), editor.paste_blocks.items.len);
}

test "backspace still removes an unblocked CRLF as one unit" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendSlice("a\r\n");
    try editor.backspace();

    try std.testing.expectEqualStrings("a", line_alloc.written());
}

test "backspace keeps adjacent paste blocks separate across CRLF" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendPaste("a\r");
    try editor.appendPaste("\n");
    try std.testing.expectEqual(@as(usize, 2), editor.paste_blocks.items.len);

    try editor.backspace();

    try std.testing.expectEqualStrings("a\r", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items.len);
}

test "deleteForward keeps a newline whose carriage return ends a paste block" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    // The block covers "\nb"; the \r in front of it is outside, so deleting
    // forward from the \r must not swallow the block's newline.
    try editor.appendSlice("a\r");
    try editor.appendPaste("\nb");
    try editor.moveHome();
    try editor.moveRight();
    try std.testing.expectEqual(@as(usize, 1), editor.cursor);

    try editor.deleteForward();

    try std.testing.expectEqualStrings("a\nb", line_alloc.written());
    try std.testing.expectEqual(@as(usize, 1), editor.paste_blocks.items[0].start);
    try std.testing.expectEqual(@as(usize, 3), editor.paste_blocks.items[0].end);
}

test "a CRLF that straddles a paste block renders as two separate units" {
    var line_alloc = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    defer editor.deinit();

    try editor.appendSlice("a\r");
    try editor.appendPaste("\nb");
    try editor.redraw();

    // The lone carriage return is escaped and the block still renders compact.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "a␍[pasted 2 lines]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "a\r\nb") == null);
}

test "editor methods work when called out of line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try @call(.never_inline, LineEditor.append, .{ &editor, 'a' });
    try @call(.never_inline, LineEditor.backspace, .{&editor});
    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("a\x08 \x08", out.written());

    try @call(.never_inline, LineEditor.appendSlice, .{ &editor, "xy" });
    try std.testing.expectEqualStrings("xy", line_alloc.written());

    try @call(.never_inline, writeMentionHighlighted, .{ &out.writer, "a @b c" });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[32m@b\x1b[0m") != null);
}

test "editor redraw with multiple cursor rows when called out of line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    for ("abcdefghi") |ch| try editor.append(ch);
    out.clearRetainingCapacity();
    try @call(.never_inline, LineEditor.redraw, .{&editor});

    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghi", out.written());
    try std.testing.expectEqual(@as(usize, 2), editor.cursor_rows);
}

test "editor legacy replace path when called out of line" {
    const allocator = std.testing.allocator;
    var history = prompt_history.History.init(allocator, "");
    defer history.deinit();
    try history.add("first");

    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, &history, null);
    try @call(.never_inline, LineEditor.historyPrevious, .{&editor});

    try std.testing.expectEqualStrings("first", line_alloc.written());
    try std.testing.expectEqualStrings(
        terminal.move_to_line_start ++ terminal.clear_to_end_of_line ++ "> first",
        out.written(),
    );
}

test "editor moveLeft redraws and parks the cursor before the last char" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("ac");
    out.clearRetainingCapacity();
    try editor.moveLeft();

    try std.testing.expectEqualStrings("\r\x1b[J> ac\x1b[4G", out.written());
}

test "editor moveLeft is a no-op at the start of the buffer" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.moveLeft();

    try std.testing.expectEqualStrings("", out.written());
}

test "editor moveLeft steps over a whole multi-byte code point" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("a中");
    out.clearRetainingCapacity();
    try editor.moveLeft();

    try std.testing.expectEqualStrings("\r\x1b[J> a中\x1b[4G", out.written());
}

test "editor moveLeft positions the cursor on the second wrapped row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghijk");
    out.clearRetainingCapacity();
    try editor.moveLeft();

    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghijk\x1b[3G", out.written());
}

test "editor moveLeft from the second row back to the first moves the cursor up" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghij");
    for (0..2) |_| try editor.moveLeft();
    out.clearRetainingCapacity();
    // The cursor rests at the start of the second row, so the redraw starts
    // one row up and parks the cursor at the end of the first row.
    try editor.moveLeft();

    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghij\x1b[1A\x1b[10G", out.written());
}

test "editor moveLeft from text ending at the edge leaves the forced-wrap row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefgh");
    out.clearRetainingCapacity();
    try editor.moveLeft();

    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefgh \x1b[1A\x1b[10G", out.written());
}

test "editor parkAtInputEnd moves the terminal cursor to the last input row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghijk");
    try editor.moveHome();
    out.clearRetainingCapacity();
    try editor.parkAtInputEnd();

    try std.testing.expectEqualStrings("\x1b[1B", out.written());
    try std.testing.expectEqual(@as(usize, 2), editor.cursor_rows);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "editor parkAtInputEnd counts the forced-wrap row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefgh");
    try editor.moveHome();
    out.clearRetainingCapacity();
    try editor.parkAtInputEnd();

    try std.testing.expectEqualStrings("\x1b[1B", out.written());
    try std.testing.expectEqual(@as(usize, 2), editor.cursor_rows);
}

test "editor parkAtInputEnd is a no-op on the last row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghijk");
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.parkAtInputEnd();

    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqual(@as(usize, 2), editor.cursor_rows);
}

test "editor redraw after parkAtInputEnd starts from the last input row" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghijk");
    try editor.moveHome();
    try editor.parkAtInputEnd();
    out.clearRetainingCapacity();
    try editor.redraw();

    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghijk\x1b[1A\x1b[3G", out.written());
}

test "editor append inserts at the cursor and keeps it after the new char" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("ac");
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.append('b');

    try std.testing.expectEqualStrings("abc", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> abc\x1b[5G", out.written());
}

test "editor appendSlice inserts a multi-byte code point mid-line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("ab");
    try editor.moveLeft();
    try editor.appendSlice("中");
    try editor.appendSlice("é");

    try std.testing.expectEqualStrings("a中éb", line_alloc.written());
}

test "editor moveRight steps over a code point and stops at the end" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("a中b");
    try editor.moveLeft();
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.moveRight();
    try std.testing.expectEqualStrings("\r\x1b[J> a中b\x1b[6G", out.written());

    try editor.moveRight();
    out.clearRetainingCapacity();
    try editor.moveRight();
    try std.testing.expectEqualStrings("", out.written());
}

test "editor moveHome and moveEnd jump across wrapped rows" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("abcdefghijkl");
    out.clearRetainingCapacity();
    try editor.moveHome();
    try std.testing.expectEqualStrings("\r\x1b[1A\x1b[J> abcdefghijkl\x1b[1A\x1b[3G", out.written());

    out.clearRetainingCapacity();
    try editor.moveEnd();
    try std.testing.expectEqualStrings("\r\x1b[J> abcdefghijkl", out.written());
}

test "editor backspace deletes the code point before a mid-line cursor" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("a中c");
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("ac", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> ac\x1b[4G", out.written());
}

test "editor deleteForward deletes the code point under the cursor" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("a中c");
    try editor.moveHome();
    try editor.moveRight();
    out.clearRetainingCapacity();
    try editor.deleteForward();

    try std.testing.expectEqualStrings("ac", line_alloc.written());
    try std.testing.expectEqualStrings("\r\x1b[J> ac\x1b[4G", out.written());
}

test "editor deleteForward is a no-op at the end of the buffer" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 10);
    try editor.appendSlice("ab");
    out.clearRetainingCapacity();
    try editor.deleteForward();

    try std.testing.expectEqualStrings("ab", line_alloc.written());
    try std.testing.expectEqualStrings("", out.written());
}

/// Types `text`, runs `ops` on the editor, then inserts a `|` marker so the
/// resulting buffer shows where the cursor landed.
fn expectCursorAfter(text: []const u8, ops: []const *const fn (*LineEditor) anyerror!void, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    try editor.appendSlice(text);
    for (ops) |op| try op(&editor);
    try editor.append('|');
    try std.testing.expectEqualStrings(expected, line_alloc.written());
}

test "editor moveWordLeft stops at the start of each word" {
    const L = LineEditor.moveWordLeft;
    try expectCursorAfter("read src/main.zig", &.{L}, "read src/main.|zig");
    try expectCursorAfter("read src/main.zig", &.{ L, L }, "read src/|main.zig");
    try expectCursorAfter("read src/main.zig", &.{ L, L, L, L }, "|read src/main.zig");
    try expectCursorAfter("read src/main.zig", &.{ L, L, L, L, L }, "|read src/main.zig");
    try expectCursorAfter("hello   ", &.{L}, "|hello   ");
    try expectCursorAfter("héllo wörld", &.{L}, "héllo |wörld");
    try expectCursorAfter("snake_case", &.{L}, "|snake_case");
}

test "editor moveWordRight stops at the end of each word" {
    const H = LineEditor.moveHome;
    const R = LineEditor.moveWordRight;
    try expectCursorAfter("read src/main.zig", &.{ H, R }, "read| src/main.zig");
    try expectCursorAfter("read src/main.zig", &.{ H, R, R }, "read src|/main.zig");
    try expectCursorAfter("read src/main.zig", &.{ H, R, R, R, R, R }, "read src/main.zig|");
    try expectCursorAfter("   hello", &.{ H, R }, "   hello|");
    try expectCursorAfter("héllo wörld", &.{ H, R }, "héllo| wörld");
}

test "editor deleteWordBackward removes the word before the cursor" {
    const B = LineEditor.deleteWordBackward;
    const L = LineEditor.moveWordLeft;
    try expectCursorAfter("read src/main.zig", &.{B}, "read src/main.|");
    try expectCursorAfter("read src/main.zig", &.{ B, B }, "read src/|");
    try expectCursorAfter("hello world  ", &.{B}, "hello |");
    try expectCursorAfter("hello wörld", &.{ L, B }, "|wörld");
    try expectCursorAfter("", &.{B}, "|");
}

test "editor deleteWordForward removes the word after the cursor" {
    const H = LineEditor.moveHome;
    const F = LineEditor.deleteWordForward;
    try expectCursorAfter("read src/main.zig", &.{ H, F }, "| src/main.zig");
    try expectCursorAfter("read src/main.zig", &.{ H, F, F }, "|/main.zig");
    try expectCursorAfter("héllo wörld", &.{ H, F, F }, "|");
    try expectCursorAfter("abc", &.{F}, "abc|");
}

test "editor deleteWhitespaceWordBackward removes back to the previous whitespace" {
    const W = LineEditor.deleteWhitespaceWordBackward;
    try expectCursorAfter("read src/main.zig", &.{W}, "read |");
    try expectCursorAfter("read src/main.zig  ", &.{W}, "read |");
    try expectCursorAfter("read src/main.zig", &.{ W, W }, "|");
}

test "editor killToStart and killToEnd remove text on either side of the cursor" {
    const L = LineEditor.moveWordLeft;
    try expectCursorAfter("hello big world", &.{ L, LineEditor.killToStart }, "|world");
    try expectCursorAfter("hello big world", &.{ L, LineEditor.killToEnd }, "hello big |");
    try expectCursorAfter("hello", &.{LineEditor.killToEnd}, "hello|");
}

test "editor without width moves the cursor with relative column moves" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try editor.appendSlice("a中b");
    out.clearRetainingCapacity();
    try editor.moveHome();
    try std.testing.expectEqualStrings("\x1b[4D", out.written());

    out.clearRetainingCapacity();
    try editor.moveWordRight();
    try std.testing.expectEqualStrings("\x1b[4C", out.written());
}

test "editor without width rewrites the tail when inserting mid-line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try editor.appendSlice("ac");
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.append('b');

    try std.testing.expectEqualStrings("abc", line_alloc.written());
    try std.testing.expectEqualStrings("\x1b[1Dabc\x1b[K\x1b[1D", out.written());
}

test "editor without width rewrites the tail when deleting mid-line" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, null);
    try editor.appendSlice("abc");
    try editor.moveLeft();
    out.clearRetainingCapacity();
    try editor.backspace();

    try std.testing.expectEqualStrings("ac", line_alloc.written());
    try std.testing.expectEqualStrings("\x1b[2Dac\x1b[K\x1b[1D", out.written());

    try editor.moveHome();
    out.clearRetainingCapacity();
    try editor.killToEnd();
    try std.testing.expectEqualStrings("", line_alloc.written());
    try std.testing.expectEqualStrings("\x1b[K", out.written());
}

test "editor handleKey dispatches decoded editing keys" {
    const allocator = std.testing.allocator;
    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, null, 80);
    try editor.appendSlice("one two three");
    try editor.handleKey(.word_left);
    try editor.handleKey(.left);
    try editor.handleKey(.right);
    try editor.handleKey(.delete_word_backward);
    try std.testing.expectEqualStrings("one three", line_alloc.written());

    try editor.handleKey(.home);
    try editor.handleKey(.delete_word_forward);
    try editor.handleKey(.delete);
    try std.testing.expectEqualStrings("three", line_alloc.written());

    try editor.handleKey(.end);
    try editor.handleKey(.unknown);
    try editor.append('!');
    try std.testing.expectEqualStrings("three!", line_alloc.written());
}

test "editor handleKey dispatches history and word-right keys" {
    const allocator = std.testing.allocator;
    var history = prompt_history.History.init(allocator, "");
    defer history.deinit();
    try history.add("earlier prompt");

    var line_alloc: std.Io.Writer.Allocating = .init(allocator);
    defer line_alloc.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var editor = LineEditor.init(&line_alloc, &out.writer, &history, 80);
    try editor.appendSlice("draft");
    try editor.handleKey(.up);
    try std.testing.expectEqualStrings("earlier prompt", line_alloc.written());

    try editor.handleKey(.home);
    try editor.handleKey(.word_right);
    try std.testing.expectEqual(@as(usize, "earlier".len), editor.cursor);

    try editor.handleKey(.down);
    try std.testing.expectEqualStrings("draft", line_alloc.written());
}
