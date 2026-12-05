const std = @import("std");

/// A minimal screen model that interprets the escape sequences the renderer
/// emits, so tests can assert on the final visible layout.
///
/// A `height` and a scroll region make it behave like the terminals puny has
/// to cope with: cursor motion stops at the screen's edges rather than the
/// region's, a line feed only scrolls when it starts on the bottom row of the
/// region it is inside, and rows pushed off the screen are gone. That is what
/// a response taller than the window exercises. Without a height the screen is
/// unbounded, which is what most layout tests want.
pub const FakeScreen = struct {
    rows: std.ArrayList(std.ArrayList(u8)) = .empty,
    cur_row: usize = 0,
    cur_col: usize = 0,
    /// Columns before printed text wraps to the next row; null never wraps.
    width: ?usize = null,
    /// Visible rows; null keeps the screen unbounded.
    height: ?usize = null,
    /// Scroll region from DECSTBM, zero-based and inclusive.
    margins: ?Margins = null,
    /// Cursor saved by DECSC, put back by DECRC.
    saved: ?Cursor = null,

    pub const Margins = struct { top: usize, bottom: usize };
    pub const Cursor = struct { row: usize, col: usize };

    pub fn deinit(self: *FakeScreen, allocator: std.mem.Allocator) void {
        for (self.rows.items) |*r| r.deinit(allocator);
        self.rows.deinit(allocator);
    }

    pub fn feed(self: *FakeScreen, allocator: std.mem.Allocator, data: []const u8) !void {
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            if (c == 0x1b) {
                i += 1;
                if (i >= data.len) break;
                const kind = data[i];
                if (kind == '[') {
                    i = try self.feedCsi(allocator, data, i + 1);
                } else {
                    i += 1;
                    try self.feedEscape(allocator, kind);
                }
                continue;
            }
            if (c == '\r') {
                self.cur_col = 0;
            } else if (c == '\n') {
                try self.lineFeed(allocator);
                self.cur_col = 0;
            } else if (c & 0xC0 == 0x80) {
                // UTF-8 continuation bytes belong to the column already taken.
                if (self.cur_row < self.rows.items.len) {
                    try self.rows.items[self.cur_row].append(allocator, c);
                }
            } else {
                if (self.height) |h| {
                    if (h == 0) {
                        i += 1;
                        continue;
                    }
                    if (self.cur_row >= h) self.cur_row = h - 1;
                }
                if (self.width) |w| {
                    if (self.cur_col >= w) {
                        self.cur_col = 0;
                        try self.lineFeed(allocator);
                    }
                }
                while (self.rows.items.len <= self.cur_row) {
                    try self.rows.append(allocator, .empty);
                }
                const row = &self.rows.items[self.cur_row];
                while (row.items.len < self.cur_col) try row.append(allocator, ' ');
                try row.append(allocator, c);
                self.cur_col += 1;
            }
            i += 1;
        }
    }

    /// Parses a CSI sequence starting just after `ESC [` at `start`, applies it,
    /// and returns the index after its final byte.
    fn feedCsi(self: *FakeScreen, allocator: std.mem.Allocator, data: []const u8, start: usize) !usize {
        var i = start;
        var params = [_]?usize{ null, null };
        var count: usize = 0;
        var pending: ?usize = null;
        while (i < data.len) {
            const b = data[i];
            if (b >= '0' and b <= '9') {
                pending = (pending orelse 0) * 10 + (b - '0');
                i += 1;
                continue;
            }
            if (b == ';' or b == ':') {
                if (count < params.len) params[count] = pending;
                count += 1;
                pending = null;
                i += 1;
                continue;
            }
            break;
        }
        if (i >= data.len) return i;
        const final = data[i];
        i += 1;
        if (count < params.len) params[count] = pending;
        try self.applyCsi(allocator, final, params);
        return i;
    }

    fn applyCsi(self: *FakeScreen, allocator: std.mem.Allocator, final: u8, params: [2]?usize) !void {
        switch (final) {
            'A' => self.cur_row -|= repeated(params[0]),
            'B' => self.cur_row = self.down(repeated(params[0])),
            'G' => self.cur_col = 0,
            'H', 'f' => {
                self.cur_row = self.clampRow((params[0] orelse 1) -| 1);
                self.cur_col = (params[1] orelse 1) -| 1;
            },
            'J' => try self.eraseToEnd(allocator),
            'K' => {
                while (self.rows.items.len <= self.cur_row) {
                    try self.rows.append(allocator, .empty);
                }
                const row = &self.rows.items[self.cur_row];
                // CSI 2 K clears the whole line; otherwise erase from the cursor.
                const keep = if (params[0] == 2) 0 else self.cur_col;
                if (row.items.len > keep) row.shrinkRetainingCapacity(keep);
            },
            'M' => try self.deleteLine(allocator),
            'm' => {},
            'r' => self.setMargins(params),
            else => {},
        }
    }

    fn feedEscape(self: *FakeScreen, allocator: std.mem.Allocator, kind: u8) !void {
        switch (kind) {
            'D' => try self.lineFeed(allocator), // IND
            'M' => try self.reverseIndex(allocator), // RI
            '7' => self.saved = .{ .row = self.cur_row, .col = self.cur_col },
            '8' => if (self.saved) |s| {
                self.cur_row = self.clampRow(s.row);
                self.cur_col = s.col;
            },
            else => {},
        }
    }

    /// Number of times a parameter asks for, with an absent or zero parameter
    /// meaning once.
    fn repeated(param: ?usize) usize {
        const n = param orelse return 1;
        return if (n > 0) n else 1;
    }

    fn down(self: *const FakeScreen, count: usize) usize {
        const limit = if (self.height) |h| h -| 1 else self.rows.items.len;
        return @min(self.cur_row + count, limit);
    }

    fn clampRow(self: *const FakeScreen, row: usize) usize {
        const h = self.height orelse return row;
        return @min(row, h -| 1);
    }

    fn setMargins(self: *FakeScreen, params: [2]?usize) void {
        if (params[0] == null and params[1] == null) {
            self.margins = null;
            return;
        }
        const top = (params[0] orelse 1) -| 1;
        const bottom = (params[1] orelse (self.height orelse 1)) -| 1;
        if (top >= bottom) {
            self.margins = null;
            return;
        }
        self.margins = .{ .top = top, .bottom = bottom };
    }

    /// One row down for a line feed, a wrap, or an index: scrolls when the row
    /// is one a line feed cannot leave.
    fn lineFeed(self: *FakeScreen, allocator: std.mem.Allocator) !void {
        const height = self.height orelse {
            self.cur_row += 1;
            return;
        };
        if (height == 0) return;
        if (self.margins) |m| {
            if (self.cur_row == m.bottom) return self.scroll(allocator, m.top, m.bottom);
            // Below its bottom margin the region cannot scroll, so the row is
            // where everything written from here on is stuck.
            if (self.cur_row + 1 < height) self.cur_row += 1;
            return;
        }
        if (self.cur_row + 1 < height) {
            self.cur_row += 1;
        } else {
            try self.scroll(allocator, 0, height - 1);
        }
    }

    fn reverseIndex(self: *FakeScreen, allocator: std.mem.Allocator) !void {
        if (self.cur_row > 0) {
            self.cur_row -= 1;
            return;
        }
        const height = self.height orelse return;
        if (height == 0) return;
        const bottom = if (self.margins) |m| m.bottom else height - 1;
        while (self.rows.items.len <= bottom) try self.rows.append(allocator, .empty);
        try self.rows.insert(allocator, 0, .empty);
        var removed = self.rows.orderedRemove(bottom + 1);
        removed.deinit(allocator);
    }

    fn scroll(self: *FakeScreen, allocator: std.mem.Allocator, top: usize, bottom: usize) !void {
        while (self.rows.items.len <= bottom) {
            try self.rows.append(allocator, .empty);
        }
        var removed = self.rows.orderedRemove(top);
        removed.deinit(allocator);
        try self.rows.insert(allocator, bottom, .empty);
    }

    fn deleteLine(self: *FakeScreen, allocator: std.mem.Allocator) !void {
        if (self.cur_row >= self.rows.items.len) return;
        var removed = self.rows.orderedRemove(self.cur_row);
        removed.deinit(allocator);
        // Deleting inside a scroll region fills its last row with a blank
        // rather than shortening the screen.
        if (self.margins) |m| {
            try self.rows.insert(allocator, @min(m.bottom, self.rows.items.len), .empty);
        }
    }

    fn eraseToEnd(self: *FakeScreen, allocator: std.mem.Allocator) !void {
        while (self.rows.items.len <= self.cur_row) {
            try self.rows.append(allocator, .empty);
        }
        const row = &self.rows.items[self.cur_row];
        if (row.items.len > self.cur_col) row.shrinkRetainingCapacity(self.cur_col);
        for (self.rows.items[self.cur_row + 1 ..]) |*r| r.deinit(allocator);
        try self.rows.resize(allocator, self.cur_row + 1);
    }

    pub fn toText(self: *FakeScreen, allocator: std.mem.Allocator) ![]const u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var last_non_empty: usize = 0;
        for (self.rows.items, 0..) |row, idx| {
            if (row.items.len > 0) last_non_empty = idx + 1;
        }
        for (self.rows.items[0..last_non_empty], 0..) |row, idx| {
            if (idx > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, row.items);
        }
        return out.toOwnedSlice(allocator);
    }
};

test "FakeScreen handles dangling escapes, cursor moves, and erases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{};
    defer screen.deinit(arena);

    try screen.feed(arena, "a\nbc\x1b[1A");
    try screen.feed(arena, "X");
    try screen.feed(arena, "\x1b[1B");
    try screen.feed(arena, "Y\x1b");
    try screen.feed(arena, "\x1b[");
    try screen.feed(arena, "\x1b[2K");
    try screen.feed(arena, "\x1b[1B");
    try screen.feed(arena, "\x1b[0J");
    try screen.feed(arena, "\x1b[3;5A");

    const text = try screen.toText(arena);
    defer arena.free(text);
    // CSI 2 K wiped the "bcY" row; the padded "X" stays on the first row.
    try std.testing.expectEqualStrings("a X", text);
}

test "FakeScreen deletes the cursor row and shifts later rows up" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{};
    defer screen.deinit(arena);

    try screen.feed(arena, "one\ntwo\nthree\x1b[1A\x1b[M");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("one\nthree", text);
}

test "FakeScreen wraps printed text at its width" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .width = 3 };
    defer screen.deinit(arena);

    try screen.feed(arena, "abcdef\nxyz\r\n→ab");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("abc\ndef\nxyz\n→ab", text);
}

test "FakeScreen clears to the end of the line or the whole line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{};
    defer screen.deinit(arena);

    // Erase from the cursor, then the whole line, then on a row not drawn yet.
    try screen.feed(arena, "abcdef\nxy\x1b[1A\x1b[K");
    try screen.feed(arena, "\x1b[1B\x1b[2K");
    try screen.feed(arena, "\n\n\x1b[Kz");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("ab\n\n\nz", text);
}

test "FakeScreen scrolls the screen when a height is set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 4 };
    defer screen.deinit(arena);

    for (0..10) |i| {
        try screen.feed(arena, try std.fmt.allocPrint(arena, "line {d}\n", .{i}));
    }

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("line 7\nline 8\nline 9", text);
}

test "a scroll region scrolls its own rows and leaves the reserved ones alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 6 };
    defer screen.deinit(arena);

    // The bar's shape: four output rows, then the empty spacer and the input.
    try screen.feed(arena, "\x1b[1;4r\x1b[5;1Hspacer\x1b[6;1H> ");
    try screen.feed(arena, "\x1b[1;1Ha\nb\nc\nd\ne\nf\n");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("d\ne\nf\n\nspacer\n> ", text);
}

test "cursor motion stops at the screen, not at the region's margin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 6 };
    defer screen.deinit(arena);

    try screen.feed(arena, "\x1b[1;4r\x1b[1;1H\x1b[99B");
    try std.testing.expectEqual(@as(usize, 5), screen.cur_row);
    try screen.feed(arena, "\x1b[99A");
    try std.testing.expectEqual(@as(usize, 0), screen.cur_row);
}

test "a line feed below the region moves at most to the last row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 4 };
    defer screen.deinit(arena);

    // The cursor leaves the region for its last row and cannot scroll there.
    try screen.feed(arena, "\x1b[1;2r\x1b[4;1H\n\n\nx");

    try std.testing.expectEqual(@as(usize, 3), screen.cur_row);
    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("\n\n\nx", text);
}

test "cursor position sets both the row and the column" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 4 };
    defer screen.deinit(arena);

    try screen.feed(arena, "\x1b[3;4Hx");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("\n\n   x", text);
}

test "deleting a line inside a region keeps the rows below it in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 5 };
    defer screen.deinit(arena);

    try screen.feed(arena, "\x1b[1;3r\x1b[5;1H> ");
    try screen.feed(arena, "\x1b[1;1Hone\ntwo\nthree");
    try screen.feed(arena, "\x1b[1;1H\x1b[M");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("two\nthree\n\n\n> ", text);
}

test "saving and restoring the cursor keeps a painted bar from moving it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = FakeScreen{ .height = 5 };
    defer screen.deinit(arena);

    try screen.feed(arena, "one\x1b7\x1b[5;1H\x1b[2K> \x1b8two");

    const text = try screen.toText(arena);
    try std.testing.expectEqualStrings("onetwo\n\n\n\n> ", text);
}
