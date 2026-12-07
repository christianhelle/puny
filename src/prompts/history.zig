const std = @import("std");
const builtin = @import("builtin");
const atomic_write = @import("../core/atomic_write.zig");
const prompt_file = @import("prompt_file.zig");

pub const History = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList([]const u8),
    path: []const u8,
    browsing_index: ?usize,
    saved_current: ?[]const u8,
    max_entries: usize,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) History {
        return .{
            .allocator = allocator,
            .entries = .empty,
            .path = path,
            .browsing_index = null,
            .saved_current = null,
            .max_entries = 1000,
        };
    }

    pub fn deinit(self: *History) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry);
        }
        self.entries.deinit(self.allocator);
        if (self.saved_current) |current| {
            self.allocator.free(current);
        }
    }

    pub fn load(self: *History, io: std.Io) !void {
        const cwd = std.Io.Dir.cwd();
        const data = cwd.readFileAlloc(io, self.path, self.allocator, .unlimited) catch |err|
            switch (err) {
                error.FileNotFound => return,
                else => |e| return e,
            };
        defer self.allocator.free(data);

        const parsed = std.json.parseFromSlice([]const []const u8, self.allocator, data, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_if_needed,
        }) catch |err| {
            std.log.warn(
                "failed to parse prompt history at {s}: {s}. starting fresh.",
                .{ self.path, @errorName(err) },
            );
            return;
        };
        defer parsed.deinit();

        for (parsed.value) |entry| {
            const copy = try self.allocator.dupe(u8, entry);
            try self.entries.append(self.allocator, copy);
        }
    }

    pub fn save(self: *const History, io: std.Io) !void {
        const dir = std.fs.path.dirname(self.path) orelse return error.BadPath;
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, dir) catch |err| {
            std.log.warn(
                "failed to create prompt history directory {s}: {s}. history will not be saved.",
                .{ dir, @errorName(err) },
            );
            return;
        };

        const buffer = try std.json.Stringify.valueAlloc(
            self.allocator,
            self.entries.items,
            .{ .whitespace = .indent_2 },
        );
        defer self.allocator.free(buffer);

        // Replaced through an owner-only staging file, so prompts are never
        // readable by other users and an interrupted write never empties the
        // history. The rename also drops whatever mode an older file had.
        const filename = std.fs.path.basename(self.path);
        atomic_write.writeAtomically(io, self.allocator, dir, filename, buffer, .{
            .restrict_permissions = true,
        }) catch |err| {
            std.log.warn(
                "failed to save prompt history to {s}: {s}. history will not be saved.",
                .{ self.path, @errorName(err) },
            );
        };
    }

    pub fn add(self: *History, text: []const u8) !void {
        if (text.len == 0) return;

        const multiline = std.mem.indexOfAny(u8, text, "\r\n") != null;
        const entry = if (multiline) text else std.mem.trim(u8, text, &std.ascii.whitespace);
        const command = std.mem.trim(u8, entry, &std.ascii.whitespace);
        if (entry.len == 0 or command.len == 0) return;
        if (std.mem.startsWith(u8, command, "/") and !isFileCommand(command)) return;
        if (std.mem.startsWith(u8, command, "/file ") and fileSourceHasCredentials(command["/file ".len..])) return;

        // Avoid consecutive duplicates.
        if (self.entries.items.len > 0) {
            const last = self.entries.items[self.entries.items.len - 1];
            if (std.mem.eql(u8, last, entry)) return;
        }

        const copy = try self.allocator.dupe(u8, entry);
        try self.entries.append(self.allocator, copy);

        while (self.entries.items.len > self.max_entries) {
            self.allocator.free(self.entries.items[0]);
            _ = self.entries.orderedRemove(0);
        }
    }

    /// `/file <source>` commands are stored so a user can re-run a prompt file from
    /// history after editing it. Other slash commands are transient input and
    /// are not stored.
    fn isFileCommand(text: []const u8) bool {
        return std.mem.startsWith(u8, text, "/file ");
    }

    /// Returns true when `source` is an http(s) URL that embeds credentials in
    /// its userinfo (e.g. `https://user:secret@host/...`). Such URLs must not
    /// be written to prompt history in plaintext.
    fn fileSourceHasCredentials(source: []const u8) bool {
        if (!prompt_file.isHttpUrl(source)) return false;
        const scheme_end = (std.mem.indexOf(u8, source, "://") orelse return false) + 3;
        const rest = source[scheme_end..];
        const path_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const at = std.mem.indexOfScalar(u8, rest, '@') orelse return false;
        return at < path_start;
    }

    pub fn clear(self: *History) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry);
        }
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        if (self.saved_current) |current| {
            self.allocator.free(current);
            self.saved_current = null;
        }
        self.browsing_index = null;
    }

    pub fn resetNavigation(self: *History) void {
        self.browsing_index = null;
        if (self.saved_current) |current| {
            self.allocator.free(current);
            self.saved_current = null;
        }
    }

    pub fn previous(self: *History, current: []const u8) ?[]const u8 {
        if (self.entries.items.len == 0) return null;

        if (self.browsing_index == null) {
            const current_copy = self.allocator.dupe(u8, current) catch return null;
            self.saved_current = current_copy;
            self.browsing_index = self.entries.items.len - 1;
        } else if (self.browsing_index.? > 0) {
            self.browsing_index = self.browsing_index.? - 1;
        } else {
            return null;
        }

        return self.entries.items[self.browsing_index.?];
    }

    pub fn next(self: *History) ?[]const u8 {
        const index = self.browsing_index orelse return null;

        if (index + 1 >= self.entries.items.len) {
            self.browsing_index = null;
            return null;
        }

        self.browsing_index = index + 1;
        return self.entries.items[self.browsing_index.?];
    }

    pub fn currentDraft(self: *const History) ?[]const u8 {
        return self.saved_current;
    }
};

pub fn historyPath(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.os.tag == .windows) {
        const base = environ_map.get("APPDATA") orelse environ_map.get("USERPROFILE") orelse return error.NoConfigDir;
        return std.fs.path.join(allocator, &.{ base, "puny", "prompt_history.json" });
    }

    if (environ_map.get("XDG_CONFIG_HOME")) |base| {
        return std.fs.path.join(allocator, &.{ base, "puny", "prompt_history.json" });
    }

    const home = environ_map.get("HOME") orelse return error.NoConfigDir;
    return std.fs.path.join(allocator, &.{ home, ".config", "puny", "prompt_history.json" });
}

test "add ignores empty and non-file slash commands" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("");
    try history.add("/quit");
    try history.add(" /quit");
    try std.testing.expectEqual(@as(usize, 0), history.entries.items.len);
}

test "add stores /file commands so they can be re-run from history" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("/file spec.md");
    try history.add("/file spec.md");
    try history.add(" /file https://example.com/prompt.md ");
    try std.testing.expectEqual(@as(usize, 2), history.entries.items.len);
    try std.testing.expectEqualStrings("/file spec.md", history.entries.items[0]);
    try std.testing.expectEqualStrings("/file https://example.com/prompt.md", history.entries.items[1]);
}

test "add does not persist /file urls that embed credentials in the userinfo" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("/file https://user:secret@example.com/prompt.md");
    try history.add("/file https://token@example.com/prompt.md");
    try history.add("/file https://example.com/prompt.md");
    try std.testing.expectEqual(@as(usize, 1), history.entries.items.len);
    try std.testing.expectEqualStrings("/file https://example.com/prompt.md", history.entries.items[0]);
}

test "add persists /file urls with an @ inside the path" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("/file https://example.com/repos/@user/prompt.md");
    try std.testing.expectEqual(@as(usize, 1), history.entries.items.len);
    try std.testing.expectEqualStrings("/file https://example.com/repos/@user/prompt.md", history.entries.items[0]);
}

test "add stores prompts and avoids consecutive duplicates" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("hello");
    try history.add("hello");
    try history.add("world");
    try std.testing.expectEqual(@as(usize, 2), history.entries.items.len);
    try std.testing.expectEqualStrings("hello", history.entries.items[0]);
    try std.testing.expectEqualStrings("world", history.entries.items[1]);
}

test "clear removes all entries and resets navigation" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("first");
    try history.add("second");
    _ = history.previous("draft");
    try std.testing.expectEqual(@as(usize, 2), history.entries.items.len);
    try std.testing.expect(history.saved_current != null);

    history.clear();

    try std.testing.expectEqual(@as(usize, 0), history.entries.items.len);
    try std.testing.expectEqual(@as(?usize, null), history.browsing_index);
    try std.testing.expectEqual(@as(?[]const u8, null), history.saved_current);

    try history.add("after");
    try std.testing.expectEqual(@as(usize, 1), history.entries.items.len);
    try std.testing.expectEqualStrings("after", history.entries.items[0]);
}

test "navigation moves through history and restores current draft" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("first");
    try history.add("second");
    try history.add("third");

    try std.testing.expectEqualStrings("third", history.previous("current draft").?);
    try std.testing.expectEqualStrings("second", history.previous("ignored").?);
    try std.testing.expectEqualStrings("first", history.previous("ignored").?);
    try std.testing.expectEqual(@as(?[]const u8, null), history.previous("ignored"));

    try std.testing.expectEqualStrings("second", history.next().?);
    try std.testing.expectEqualStrings("third", history.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), history.next());
    try std.testing.expectEqualStrings("current draft", history.currentDraft().?);
}

test "reset navigation clears browsing state" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("entry");
    _ = history.previous("draft");
    history.resetNavigation();

    try std.testing.expectEqual(@as(?usize, null), history.browsing_index);
    try std.testing.expectEqual(@as(?[]const u8, null), history.saved_current);
}

test "load and save round trip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const path = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-prompt-history.json" });
    defer allocator.free(path);

    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var history = History.init(allocator, path);
        try history.add("alpha");
        try history.add("beta");
        try history.save(io);
        history.deinit();
    }

    {
        var history = History.init(allocator, path);
        defer history.deinit();
        try history.load(io);
        try std.testing.expectEqual(@as(usize, 2), history.entries.items.len);
        try std.testing.expectEqualStrings("alpha", history.entries.items[0]);
        try std.testing.expectEqualStrings("beta", history.entries.items[1]);
    }

    try std.Io.Dir.cwd().deleteFile(io, path);
}

test "save tolerates inaccessible history path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const obstructing_path = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-history-obstruction" });
    defer allocator.free(obstructing_path);

    // Simulate a leftover directory from an interrupted run: a stale fixture
    // must not break the setup that creates the file obstruction.
    std.Io.Dir.cwd().createDirPath(io, obstructing_path) catch {};

    std.Io.Dir.cwd().deleteTree(io, obstructing_path) catch {};

    {
        var file = try std.Io.Dir.cwd().createFile(io, obstructing_path, .{});
        defer file.close(io);
    }
    defer std.Io.Dir.cwd().deleteTree(io, obstructing_path) catch {};

    const history_path = try std.fs.path.join(allocator, &.{ obstructing_path, "prompt_history.json" });
    defer allocator.free(history_path);

    var history = History.init(allocator, history_path);
    defer history.deinit();
    try history.add("alpha");

    // The obstruction is intentional, so the warning it triggers is expected
    // noise. Silence it so the test output stays clean.
    const prev_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = prev_log_level;

    try history.save(io);
}

test "save writes history with owner-only permissions" {
    if (comptime builtin.os.tag == .windows) return;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const path = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-history-permissions.json" });
    defer allocator.free(path);

    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var history = History.init(allocator, path);
        try history.add("alpha");
        try history.save(io);
        history.deinit();
    }

    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), st.permissions.toMode() & 0o077);

    try std.Io.Dir.cwd().deleteFile(io, path);
}

test "save tolerates a directory at the history path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const history_dir = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-history-dir-target" });
    defer allocator.free(history_dir);
    defer std.Io.Dir.cwd().deleteTree(io, history_dir) catch {};

    var history = History.init(allocator, history_dir);
    defer history.deinit();
    try history.add("alpha");

    const prev_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = prev_log_level;

    try history.save(io);
}

test "history size is capped" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();
    history.max_entries = 3;

    try history.add("a");
    try history.add("b");
    try history.add("c");
    try history.add("d");
    try std.testing.expectEqual(@as(usize, 3), history.entries.items.len);
    try std.testing.expectEqualStrings("b", history.entries.items[0]);
    try std.testing.expectEqualStrings("c", history.entries.items[1]);
    try std.testing.expectEqualStrings("d", history.entries.items[2]);
}

test "historyPath prefers XDG_CONFIG_HOME" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/xdg");
    try env.put("HOME", "/home/user");

    const path = try historyPath(std.testing.allocator, &env);
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/xdg/puny/prompt_history.json", path);
}

test "historyPath falls back to HOME/.config" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/user");

    const path = try historyPath(std.testing.allocator, &env);
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/home/user/.config/puny/prompt_history.json", path);
}

test "historyPath fails without HOME or XDG_CONFIG_HOME" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try std.testing.expectError(error.NoConfigDir, historyPath(std.testing.allocator, &env));
}

test "load tolerates a missing history file" {
    var history = History.init(std.testing.allocator, "puny-test-missing-history.json");
    defer history.deinit();

    try history.load(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), history.entries.items.len);
}

test "load ignores corrupt history files" {
    const path = "puny-test-corrupt-history.json";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "not json at all" });

    var history = History.init(std.testing.allocator, path);
    defer history.deinit();

    const prev_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = prev_log_level;

    try history.load(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), history.entries.items.len);
}

test "add trims surrounding whitespace" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("  hello world  ");
    try std.testing.expectEqual(@as(usize, 1), history.entries.items.len);
    try std.testing.expectEqualStrings("hello world", history.entries.items[0]);
}

test "add preserves multiline prompt whitespace and trailing line breaks" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try history.add("  first\r\nsecond\n ");

    try std.testing.expectEqual(@as(usize, 1), history.entries.items.len);
    try std.testing.expectEqualStrings("  first\r\nsecond\n ", history.entries.items[0]);
}

test "load and save round trip multiline prompts larger than one megabyte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const path = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-long-prompt-history.json" });
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const text = try allocator.alloc(u8, 1024 * 1024 + 8);
    defer allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[text.len - 2 ..], "\r\n");

    {
        var history = History.init(allocator, path);
        defer history.deinit();
        try history.add(text);
        try history.save(io);
    }

    var restored = History.init(allocator, path);
    defer restored.deinit();
    try restored.load(io);
    try std.testing.expectEqual(@as(usize, 1), restored.entries.items.len);
    try std.testing.expectEqualSlices(u8, text, restored.entries.items[0]);
}

test "previous returns null for an empty history" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), history.previous("draft"));
}

test "next returns null without active navigation" {
    var history = History.init(std.testing.allocator, "");
    defer history.deinit();
    try history.add("entry");

    try std.testing.expectEqual(@as(?[]const u8, null), history.next());
    try std.testing.expectEqual(@as(?usize, null), history.browsing_index);
}

test "save and load round trip an empty history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const path = try std.fs.path.join(allocator, &.{ cwd, "zig-out", "test-empty-prompt-history.json" });
    defer allocator.free(path);

    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var history = History.init(allocator, path);
        try history.save(io);
        history.deinit();
    }

    {
        var history = History.init(allocator, path);
        defer history.deinit();
        try history.load(io);
        try std.testing.expectEqual(@as(usize, 0), history.entries.items.len);
    }

    try std.Io.Dir.cwd().deleteFile(io, path);
}

test "fileSourceHasCredentials detects userinfo credentials" {
    try std.testing.expect(History.fileSourceHasCredentials("https://user:secret@example.com/prompt.md"));
    try std.testing.expect(History.fileSourceHasCredentials("http://token@example.com/prompt.md"));
    try std.testing.expect(!History.fileSourceHasCredentials("https://example.com/prompt.md"));
    try std.testing.expect(!History.fileSourceHasCredentials("https://example.com/repos/@user/prompt.md"));
    try std.testing.expect(!History.fileSourceHasCredentials("https://example.com/x?redirect=a@b"));
    try std.testing.expect(!History.fileSourceHasCredentials("not-a-url"));
    try std.testing.expect(!History.fileSourceHasCredentials("local/path.md"));
}
