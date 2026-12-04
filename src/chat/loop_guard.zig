//! Stops a turn that has stopped making progress.
//!
//! A model that keeps calling the same tool with the same arguments without
//! anything changing between calls is looping, and every round re-sends the
//! whole conversation to the provider. The guard counts identical calls within
//! one turn, lets the first repeat through, and refuses the third with a nudge
//! that is returned as the call's result. If the model repeats itself again in
//! the same turn, the turn is stopped.
//!
//! The counts are cleared by a successful write, edit or save: that is the
//! only evidence that the next read will see something new. A new user message
//! clears them too, because it is a new instruction rather than a loop.

const std = @import("std");

/// How many times the same call may appear in one turn before the guard acts.
/// The third call is refused, so a loop costs two wasted rounds, not a turn's
/// worth.
pub const trip_threshold: u8 = 3;

/// What the guard wants done with a call that is about to run.
pub const Verdict = enum {
    /// Run the call as usual.
    proceed,
    /// Refuse the call and return `nudgeMessage` as its result.
    nudge,
    /// Refuse the call and end the turn.
    stop,
};

/// Counts identical calls for the duration of one turn. Owned by the turn
/// loop and reset when the user sends a new message.
pub const Guard = struct {
    counts: std.AutoHashMapUnmanaged(u64, u8) = .empty,
    /// Set once the turn has spent its one nudge; the next trip stops the turn.
    nudged: bool = false,

    pub fn deinit(self: *Guard, allocator: std.mem.Allocator) void {
        self.counts.deinit(allocator);
        self.* = .{};
    }

    /// Counts this call and says whether it may run. Allocation failure lets
    /// the call through: the guard must never be the reason a turn fails.
    pub fn observe(self: *Guard, allocator: std.mem.Allocator, tool_name: []const u8, arguments: []const u8) Verdict {
        const sig = signature(tool_name, arguments);
        const seen = self.counts.get(sig) orelse 0;
        const count: u8 = if (seen == std.math.maxInt(u8)) seen else seen + 1;
        self.counts.put(allocator, sig, count) catch return .proceed;
        if (count < trip_threshold) return .proceed;
        if (self.nudged) return .stop;
        self.nudged = true;
        return .nudge;
    }

    /// Records a call that changed the working tree. Every other signature's
    /// count is cleared; this one keeps counting, so repeating the same write
    /// is still a loop.
    pub fn recordProgress(
        self: *Guard,
        allocator: std.mem.Allocator,
        tool_name: []const u8,
        arguments: []const u8,
        result: []const u8,
    ) void {
        if (!madeProgress(tool_name, result)) return;
        const sig = signature(tool_name, arguments);
        const own = self.counts.get(sig) orelse 0;
        self.counts.clearRetainingCapacity();
        if (own != 0) self.counts.put(allocator, sig, own) catch {};
    }

    /// A new instruction from the user is not a loop: start over.
    pub fn resetForNewInput(self: *Guard) void {
        self.counts.clearRetainingCapacity();
        self.nudged = false;
    }
};

/// The tools whose success means the next read sees different content.
pub fn isProgressTool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "write_file") or
        std.mem.eql(u8, tool_name, "edit_file") or
        std.mem.eql(u8, tool_name, "save_prd");
}

/// Whether a finished call actually changed something. `executeToolUnbounded`
/// turns a thrown error into a "Tool <name> failed: ..." result, and edit_file
/// reports its own failures as messages rather than errors, so both shapes
/// have to be treated as no progress.
pub fn madeProgress(tool_name: []const u8, result: []const u8) bool {
    if (!isProgressTool(tool_name)) return false;
    const failure_prefixes = [_][]const u8{
        "Tool ",
        "Unknown tool",
        "No match found",
        "Multiple matches found",
        "old_string must not be empty",
        "Write blocked",
    };
    for (failure_prefixes) |prefix| {
        if (std.mem.startsWith(u8, result, prefix)) return false;
    }
    return true;
}

/// The result returned in place of a refused call. It takes the tool result's
/// place, so the assistant's call stays paired with an answer.
pub fn nudgeMessage(allocator: std.mem.Allocator, tool_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "Not run: {s} was already called {d} times this turn with these exact arguments and nothing changed in between. " ++
            "You are repeating yourself. Use different arguments, take a different approach, or answer with what you have.",
        .{ tool_name, trip_threshold },
    );
}

/// The result returned in place of a call refused because the turn is over.
pub fn stopMessage(allocator: std.mem.Allocator, tool_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "Not run: the turn stopped because {s} was repeated with the same arguments after a warning.",
        .{tool_name},
    );
}

/// Printed by the turn loop when the guard ends a turn, so the user knows why.
pub const stop_notice = "Stopped: the model repeated a tool call after being warned. Send a message to continue.";

// ── Signatures ───────────────────────────────────────────────────────

/// A stable identity for a call: the tool name plus its arguments, with object
/// keys sorted and formatting removed. Arguments that are not valid JSON fall
/// back to their raw bytes, which keeps a malformed call from ever colliding
/// with a real one.
pub fn signature(tool_name: []const u8, arguments: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(tool_name);
    hasher.update(&[_]u8{0});

    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    hashArguments(scratch_state.allocator(), &hasher, arguments);

    return hasher.final();
}

const Tag = enum(u8) {
    null_value,
    bool_false,
    bool_true,
    integer,
    float,
    number_string,
    string,
    array,
    object,
    invalid,
};

fn hashArguments(scratch: std.mem.Allocator, hasher: *std.hash.Wyhash, arguments: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, scratch, arguments, .{ .ignore_unknown_fields = true }) catch {
        updateTag(hasher, .invalid);
        updateBytes(hasher, arguments);
        return;
    };
    defer parsed.deinit();
    hashValue(scratch, hasher, parsed.value);
}

fn hashValue(scratch: std.mem.Allocator, hasher: *std.hash.Wyhash, value: std.json.Value) void {
    switch (value) {
        .null => updateTag(hasher, .null_value),
        .bool => |b| updateTag(hasher, if (b) .bool_true else .bool_false),
        .integer => |i| {
            updateTag(hasher, .integer);
            updateInt(hasher, @as(u64, @bitCast(i)));
        },
        .float => |f| {
            updateTag(hasher, .float);
            updateInt(hasher, @as(u64, @bitCast(f)));
        },
        .number_string => |s| {
            updateTag(hasher, .number_string);
            updateBytes(hasher, s);
        },
        .string => |s| {
            updateTag(hasher, .string);
            updateBytes(hasher, s);
        },
        .array => |items| {
            updateTag(hasher, .array);
            updateInt(hasher, items.items.len);
            for (items.items) |item| hashValue(scratch, hasher, item);
        },
        .object => |object| hashObject(scratch, hasher, object),
    }
}

fn hashObject(scratch: std.mem.Allocator, hasher: *std.hash.Wyhash, object: std.json.ObjectMap) void {
    updateTag(hasher, .object);
    updateInt(hasher, object.count());

    // Sorting a copy, never the map's own key slice: the map keeps values in
    // the same order as its keys, so reordering it in place would corrupt it.
    const keys = scratch.dupe([]const u8, object.keys()) catch {
        var it = object.iterator();
        while (it.next()) |entry| {
            updateBytes(hasher, entry.key_ptr.*);
            hashValue(scratch, hasher, entry.value_ptr.*);
        }
        return;
    };
    std.mem.sort([]const u8, keys, {}, lessThanString);
    for (keys) |key| {
        updateBytes(hasher, key);
        hashValue(scratch, hasher, object.get(key).?);
    }
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn updateTag(hasher: *std.hash.Wyhash, tag: Tag) void {
    hasher.update(&[_]u8{@backingInt(tag)});
}

fn updateInt(hasher: *std.hash.Wyhash, value: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    hasher.update(&buf);
}

fn updateBytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    updateInt(hasher, bytes.len);
    hasher.update(bytes);
}

// ── Tests ────────────────────────────────────────────────────────────

fn observe(guard: *Guard, name: []const u8, arguments: []const u8) Verdict {
    return guard.observe(std.testing.allocator, name, arguments);
}

test "the third identical call is nudged" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "a different call or a different tool does not count" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"b.zig\"}");
    _ = observe(&guard, "list_directory", "{\"path\":\"a.zig\"}");
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "key order and whitespace do not change the signature" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "edit_file", "{\"path\":\"a.zig\",\"old_string\":\"x\"}");
    _ = observe(&guard, "edit_file", "{ \"old_string\" : \"x\" , \"path\" : \"a.zig\" }");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "edit_file", "{\"old_string\":\"x\",\"path\":\"a.zig\"}"));
}

test "nested key order does not change the signature" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "unknown_tool", "{\"outer\":{\"b\":1,\"a\":2}}");
    _ = observe(&guard, "unknown_tool", "{\"outer\":{\"a\":2,\"b\":1}}");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "unknown_tool", "{\"outer\":{\"a\":2,\"b\":1}}"));
}

test "unparseable arguments fall back to their raw bytes" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":");
    _ = observe(&guard, "read_file", "{\"path\":");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":"));

    // A different malformed payload is a different call.
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"other\":"));
}

test "one nudge per turn: the next trip stops it" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));

    // A different signature gets no second nudge in the same turn.
    _ = observe(&guard, "grep_search", "{\"pattern\":\"x\"}");
    _ = observe(&guard, "grep_search", "{\"pattern\":\"x\"}");
    try std.testing.expectEqual(Verdict.stop, observe(&guard, "grep_search", "{\"pattern\":\"x\"}"));

    // And the original signature keeps stopping rather than nudging again.
    try std.testing.expectEqual(Verdict.stop, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "a successful write clears other counts but not its own" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");

    guard.recordProgress(std.testing.allocator, "write_file", "{\"path\":\"b.zig\",\"content\":\"x\"}", "File written successfully.");

    // The read starts over: a write happened since it was last counted.
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "repeating the same write still trips" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    const write = "{\"path\":\"a.zig\",\"content\":\"x\"}";
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "write_file", write));
    guard.recordProgress(std.testing.allocator, "write_file", write, "File written successfully.");
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "write_file", write));
    guard.recordProgress(std.testing.allocator, "write_file", write, "File written successfully.");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "write_file", write));
}

test "a failed write is not progress" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    guard.recordProgress(std.testing.allocator, "edit_file", "{\"path\":\"a.zig\"}", "No match found for old_string.");
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "new user input resets the counts and the nudge" {
    var guard: Guard = .{};
    defer guard.deinit(std.testing.allocator);

    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    _ = observe(&guard, "read_file", "{\"path\":\"a.zig\"}");
    guard.resetForNewInput();

    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.proceed, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
    try std.testing.expectEqual(Verdict.nudge, observe(&guard, "read_file", "{\"path\":\"a.zig\"}"));
}

test "madeProgress recognizes successful writes and rejects failures" {
    try std.testing.expect(madeProgress("write_file", "File written successfully."));
    try std.testing.expect(madeProgress("edit_file", "File edited successfully."));
    try std.testing.expect(!madeProgress("read_file", "content"));

    try std.testing.expect(!madeProgress("write_file", "Tool write_file failed: AccessDenied"));
    try std.testing.expect(!madeProgress("write_file", "Unknown tool: write_file"));
    try std.testing.expect(!madeProgress("edit_file", "No match found for old_string."));
    try std.testing.expect(!madeProgress("edit_file", "Multiple matches found for old_string. Make it unique or set replace_all to true."));
    try std.testing.expect(!madeProgress("edit_file", "old_string must not be empty."));
    try std.testing.expect(!madeProgress("write_file", "Write blocked: app is in planning mode."));
}

test "the refusal messages name the tool and the rule" {
    const nudge = try nudgeMessage(std.testing.allocator, "read_file");
    defer std.testing.allocator.free(nudge);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "read_file") != null);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "Not run") != null);

    const stop = try stopMessage(std.testing.allocator, "read_file");
    defer std.testing.allocator.free(stop);
    try std.testing.expect(std.mem.indexOf(u8, stop, "Not run") != null);
    try std.testing.expect(std.mem.indexOf(u8, stop, "stopped") != null);
}
