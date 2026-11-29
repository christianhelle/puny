const std = @import("std");
const cancel = @import("../core/cancel.zig");
const openai = @import("../providers/openai.zig");
const http_client = @import("../providers/client.zig");
const redact = @import("redact.zig");
const retry = @import("../core/retry.zig");
const test_support = @import("../testing/test_support.zig");

pub const ChatRetryOutcome = union(enum) {
    success,
    cancelled,
    failed: anyerror,
};

pub fn runChatWithRetry(
    prov: anytype,
    allocator: std.mem.Allocator,
    request: openai.ChatRequest,
    callback: openai.StreamCallback,
    io: std.Io,
    random: std.Random,
    stdout_writer: *std.Io.Writer,
) !ChatRetryOutcome {
    var retry_count: usize = 0;
    const cfg = retry.default_config;

    var cancel_stderr_buf: [128]u8 = undefined;
    var cancel_stderr_fw: std.Io.File.Writer = .init(.stderr(), io, &cancel_stderr_buf);
    const cancel_stderr = &cancel_stderr_fw.interface;

    while (true) {
        cancel.beginRequest(io, cancel_stderr);

        // Drop partial state from the failed attempt so a retry does not
        // duplicate streamed content or usage in the accumulator.
        if (retry_count > 0) callback.reset();

        if (prov.chatStreaming(request, callback)) |_| {
            cancel.endRequest();
            return .success;
        } else |err| {
            cancel.endRequest();

            if (err == error.Canceled) return .cancelled;

            if (!isRetryableFailure(prov, err)) {
                try printChatFailure(prov, allocator, stdout_writer, err, null);
                try stdout_writer.flush();
                return .{ .failed = err };
            }

            retry_count += 1;
            if (retry_count >= cfg.max_retries) {
                try printChatFailure(prov, allocator, stdout_writer, err, cfg.max_retries);
                try stdout_writer.flush();
                return .{ .failed = err };
            }

            const delay_ms = retry.computeDelay(cfg, retry_count, random);
            io.sleep(.{ .nanoseconds = @as(i96, @intCast(delay_ms * std.time.ns_per_ms)) }, .awake) catch {};
        }
    }
}

/// A failure is retryable when the transport reports a transient condition or
/// when an HTTP response carried a status that indicates a temporary server
/// condition (429, 5xx).
fn isRetryableFailure(prov: anytype, err: anyerror) bool {
    if (retry.isTransientError(err)) return true;
    if (err != error.ResponseError) return false;
    const failure = lastHttpFailure(prov) orelse return false;
    return retry.isRetryableHttpStatus(failure.status);
}

fn printChatFailure(prov: anytype, allocator: std.mem.Allocator, writer: *std.Io.Writer, err: anyerror, retries: ?usize) !void {
    if (retries) |count| {
        try writer.print("\nChat failed after {d} retries: ", .{count});
    } else {
        try writer.writeAll("\nChat failed: ");
    }

    if (err == error.LlamaNotBuilt) {
        try writer.writeAll("puny was built without llama.cpp support; rebuild with -Dllama=true\n");
        return;
    }

    if (err == error.ResponseError) {
        if (lastHttpFailure(prov)) |failure| {
            const message = try formatHttpFailure(allocator, failure);
            defer allocator.free(message);
            try writer.writeAll(message);
            try writer.writeByte('\n');
            return;
        }
    }

    try writer.print("{}\n", .{err});
}

fn lastHttpFailure(prov: anytype) ?*const http_client.HttpFailure {
    const ProviderType = @typeInfo(@TypeOf(prov)).pointer.child;
    if (comptime @hasDecl(ProviderType, "lastHttpFailure")) {
        return prov.lastHttpFailure();
    }
    return null;
}

fn formatHttpFailure(allocator: std.mem.Allocator, failure: *const http_client.HttpFailure) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();

    try output.writer.print("HTTP {d} ", .{@backingInt(failure.status)});
    try writeStatusName(&output.writer, @tagName(failure.status));

    if (try responseMessage(allocator, failure.body)) |message| {
        defer allocator.free(message);
        try output.writer.writeAll(": ");
        try output.writer.writeAll(message);
    }

    return output.toOwnedSlice();
}

fn responseMessage(allocator: std.mem.Allocator, body: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch
        return sanitizeMessage(allocator, trimmed);
    defer parsed.deinit();

    const message = extractMessage(parsed.value) orelse trimmed;
    return sanitizeMessage(allocator, message);
}

fn extractMessage(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    if (value.object.get("error")) |error_value| {
        if (error_value == .object) {
            if (error_value.object.get("message")) |message| {
                if (message == .string) return message.string;
            }
        } else if (error_value == .string) {
            return error_value.string;
        }
    }
    if (value.object.get("message")) |message| {
        if (message == .string) return message.string;
    }
    return null;
}

fn sanitizeMessage(allocator: std.mem.Allocator, message: []const u8) !?[]u8 {
    const formatted = redact.formatBody(allocator, message);
    defer if (formatted.owned) allocator.free(formatted.text);

    const max_len = 512;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var pending_space = false;
    var truncated = false;
    var index: usize = 0;

    while (index < formatted.text.len) {
        const byte = formatted.text[index];
        if (byte == '\n' or byte == '\r' or byte == '\t' or byte == ' ') {
            pending_space = output.items.len > 0;
            index += 1;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) {
            index += 1;
            continue;
        }

        const sequence_len = if (byte < 0x80)
            1
        else
            std.unicode.utf8ByteSequenceLength(byte) catch {
                index += 1;
                continue;
            };
        if (index + sequence_len > formatted.text.len) {
            index += 1;
            continue;
        }
        const codepoint = std.unicode.utf8Decode(formatted.text[index..][0..sequence_len]) catch {
            index += 1;
            continue;
        };
        if (codepoint >= 0x80 and codepoint <= 0x9f) {
            index += sequence_len;
            continue;
        }

        const required = sequence_len + @intFromBool(pending_space);
        if (output.items.len + required > max_len) {
            truncated = true;
            break;
        }
        if (pending_space) {
            try output.append(allocator, ' ');
            pending_space = false;
        }
        try output.appendSlice(allocator, formatted.text[index .. index + sequence_len]);
        index += sequence_len;
    }

    if (truncated) {
        // Make room for the ellipsis by dropping whole trailing UTF-8
        // sequences (never splitting a multi-byte codepoint).
        while (output.items.len + 3 > max_len) {
            var start = output.items.len - 1;
            while (start > 0 and (output.items[start] & 0xc0) == 0x80) : (start -= 1) {}
            output.shrinkRetainingCapacity(start);
        }
        try output.appendSlice(allocator, "...");
    }
    if (output.items.len == 0) return null;
    return try output.toOwnedSlice(allocator);
}

fn writeStatusName(writer: *std.Io.Writer, status_name: []const u8) !void {
    var capitalize = true;
    for (status_name) |byte| {
        if (byte == '_') {
            try writer.writeByte(' ');
            capitalize = true;
        } else {
            try writer.writeByte(if (capitalize) std.ascii.toUpper(byte) else byte);
            capitalize = false;
        }
    }
}

test "formatHttpFailure extracts and sanitizes an API error message" {
    const failure = http_client.HttpFailure{
        .status = .internal_server_error,
        .body = @constCast("{\"error\":{\"message\":\"failed\\napi_key=secret-value\"}}"),
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    try std.testing.expectEqualStrings(
        "HTTP 500 Internal Server Error: failed api_key=************",
        formatted,
    );
}

test "formatHttpFailure keeps truncated Unicode messages valid UTF-8" {
    var body: [600]u8 = undefined;
    for (0..200) |i| {
        body[i * 3] = 0xe2;
        body[i * 3 + 1] = 0x82;
        body[i * 3 + 2] = 0xac;
    }
    const failure = http_client.HttpFailure{
        .status = .bad_gateway,
        .body = &body,
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    try std.testing.expect(std.unicode.utf8ValidateSlice(formatted));
    try std.testing.expect(formatted.len <= 512 + "HTTP 502 Bad Gateway: ".len);
    try std.testing.expect(std.mem.endsWith(u8, formatted, "..."));
}

test "formatHttpFailure drops invalid Unicode sequences" {
    var body = [_]u8{ 'b', 'a', 'd', ':', ' ', 0xed, 0xa0, 0x80, ' ', 'o', 'k' };
    const failure = http_client.HttpFailure{
        .status = .bad_gateway,
        .body = &body,
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    try std.testing.expect(std.unicode.utf8ValidateSlice(formatted));
    try std.testing.expectEqualStrings("HTTP 502 Bad Gateway: bad: ok", formatted);
}

test "formatHttpFailure does not truncate a message that fits without ellipsis" {
    var body: [510]u8 = undefined;
    @memset(&body, 'a');
    const failure = http_client.HttpFailure{
        .status = .bad_gateway,
        .body = &body,
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    try std.testing.expect(!std.mem.endsWith(u8, formatted, "..."));
    try std.testing.expectEqual(@as(usize, 510), formatted.len - "HTTP 502 Bad Gateway: ".len);
}

test "formatHttpFailure truncates an oversized message within the 512-byte limit" {
    var body: [600]u8 = undefined;
    @memset(&body, 'a');
    const failure = http_client.HttpFailure{
        .status = .bad_gateway,
        .body = &body,
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    const message_len = formatted.len - "HTTP 502 Bad Gateway: ".len;
    try std.testing.expect(message_len <= 512);
    try std.testing.expect(std.mem.endsWith(u8, formatted, "..."));
}

test "formatHttpFailure drops Unicode terminal control characters" {
    var body = [_]u8{ 'b', 'a', 'd', ':', ' ', 0xc2, 0x9b, '2', 'J', ' ', 'o', 'k' };
    const failure = http_client.HttpFailure{
        .status = .bad_gateway,
        .body = &body,
    };

    const formatted = try formatHttpFailure(std.testing.allocator, &failure);
    defer std.testing.allocator.free(formatted);

    try std.testing.expectEqualStrings("HTTP 502 Bad Gateway: bad: 2J ok", formatted);
}

const FakeChatProvider = struct {
    failures_left: usize = 0,

    pub fn chatStreaming(self: *@This(), request: openai.ChatRequest, callback: openai.StreamCallback) !void {
        _ = request;
        _ = callback;
        if (self.failures_left > 0) {
            self.failures_left -= 1;
            return error.ConnectionRefused;
        }
    }
};

fn noopStreamCallback() openai.StreamCallback {
    return .{
        .context = undefined,
        .vtable = &.{
            .event = struct {
                pub fn event(_: *anyopaque, _: openai.StreamEvent) anyerror!void {}
            }.event,
        },
    };
}

const FakeHttpStatusProvider = struct {
    failure: http_client.HttpFailure,
    failures_left: usize = 0,

    pub fn chatStreaming(self: *@This(), request: openai.ChatRequest, callback: openai.StreamCallback) !void {
        _ = request;
        _ = callback;
        if (self.failures_left > 0) {
            self.failures_left -= 1;
            return error.ResponseError;
        }
    }

    pub fn lastHttpFailure(self: *const @This()) ?*const http_client.HttpFailure {
        return &self.failure;
    }
};

test "runChatWithRetry retries a service unavailable response" {
    var recorder: test_support.RecordingIo = undefined;
    recorder.init(std.testing.allocator);
    defer recorder.deinit();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    var fake = FakeHttpStatusProvider{
        .failure = .{ .status = .service_unavailable, .body = @constCast("overloaded") },
        .failures_left = 2,
    };
    var prng = std.Random.DefaultPrng.init(7);
    const outcome = try runChatWithRetry(
        &fake,
        std.testing.allocator,
        .{ .model = "test-model", .messages = &.{}, .tools = &.{} },
        noopStreamCallback(),
        recorder.io,
        prng.random(),
        &output.writer,
    );

    try std.testing.expect(outcome == .success);
    try std.testing.expectEqual(@as(usize, 2), recorder.sleeps.items.len);
    try std.testing.expectEqualStrings("", output.written());
}

test "runChatWithRetry fails fast on a non-retryable HTTP status" {
    var recorder: test_support.RecordingIo = undefined;
    recorder.init(std.testing.allocator);
    defer recorder.deinit();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    var fake = FakeHttpStatusProvider{
        .failure = .{ .status = .bad_request, .body = @constCast("bad model") },
        .failures_left = 1,
    };
    var prng = std.Random.DefaultPrng.init(7);
    const outcome = try runChatWithRetry(
        &fake,
        std.testing.allocator,
        .{ .model = "test-model", .messages = &.{}, .tools = &.{} },
        noopStreamCallback(),
        recorder.io,
        prng.random(),
        &output.writer,
    );

    try std.testing.expectEqual(ChatRetryOutcome{ .failed = error.ResponseError }, outcome);
    try std.testing.expectEqual(@as(usize, 0), recorder.sleeps.items.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "HTTP 400 Bad Request") != null);
}

test "runChatWithRetry sleeps the canonical backoff delay between retries" {
    var recorder: test_support.RecordingIo = undefined;
    recorder.init(std.testing.allocator);
    defer recorder.deinit();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    var fake = FakeChatProvider{ .failures_left = 2 };
    var prng = std.Random.DefaultPrng.init(42);
    const outcome = try runChatWithRetry(
        &fake,
        std.testing.allocator,
        .{ .model = "test-model", .messages = &.{}, .tools = &.{} },
        noopStreamCallback(),
        recorder.io,
        prng.random(),
        &output.writer,
    );
    try std.testing.expect(outcome == .success);

    var expect_prng = std.Random.DefaultPrng.init(42);
    const expected_1: i96 = @intCast(retry.computeDelay(retry.default_config, 1, expect_prng.random()) * std.time.ns_per_ms);
    const expected_2: i96 = @intCast(retry.computeDelay(retry.default_config, 2, expect_prng.random()) * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(usize, 2), recorder.sleeps.items.len);
    try std.testing.expectEqual(expected_1, recorder.sleeps.items[0]);
    try std.testing.expectEqual(expected_2, recorder.sleeps.items[1]);
}

test "runChatWithRetry tells a build without llama.cpp how to get it" {
    if (@import("build_options").llama) return error.SkipZigTest;
    const provider = @import("../providers/provider.zig");
    const llama = @import("../providers/llama.zig");

    var recorder: test_support.RecordingIo = undefined;
    recorder.init(std.testing.allocator);
    defer recorder.deinit();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    var prov = provider.Provider{ .llama = llama.Client.init(std.testing.allocator, std.testing.io, llama.default_models_dir) };
    defer prov.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const outcome = try runChatWithRetry(
        &prov,
        std.testing.allocator,
        .{ .model = "local:x.gguf", .messages = &.{}, .tools = &.{} },
        noopStreamCallback(),
        recorder.io,
        prng.random(),
        &output.writer,
    );

    try std.testing.expectEqual(ChatRetryOutcome{ .failed = error.LlamaNotBuilt }, outcome);
    try std.testing.expectEqual(@as(usize, 0), recorder.sleeps.items.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "rebuild with -Dllama=true") != null);
}
