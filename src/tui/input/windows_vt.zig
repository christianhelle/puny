const std = @import("std");
const builtin = @import("builtin");

const windows = if (builtin.os.tag == .windows) struct {
    pub const BOOL = std.os.windows.BOOL;
    pub const DWORD = std.os.windows.DWORD;
    pub const HANDLE = std.os.windows.HANDLE;

    pub const WAIT_OBJECT_0: DWORD = 0;
    pub const WAIT_TIMEOUT: DWORD = 258;
    pub const KEY_EVENT: u16 = 0x0001;
    pub const VK_BACK: u16 = 0x08;
    pub const VK_TAB: u16 = 0x09;
    pub const VK_RETURN: u16 = 0x0D;
    pub const VK_ESCAPE: u16 = 0x1B;
    pub const VK_PRIOR: u16 = 0x21;
    pub const VK_NEXT: u16 = 0x22;
    pub const VK_END: u16 = 0x23;
    pub const VK_HOME: u16 = 0x24;
    pub const VK_LEFT: u16 = 0x25;
    pub const VK_UP: u16 = 0x26;
    pub const VK_RIGHT: u16 = 0x27;
    pub const VK_DOWN: u16 = 0x28;
    pub const VK_INSERT: u16 = 0x2D;
    pub const VK_DELETE: u16 = 0x2E;
    pub const VK_F1: u16 = 0x70;
    pub const VK_F24: u16 = 0x87;

    pub const KEY_EVENT_RECORD = extern struct {
        bKeyDown: BOOL,
        wRepeatCount: u16,
        wVirtualKeyCode: u16,
        wVirtualScanCode: u16,
        uChar: extern union {
            UnicodeChar: u16,
            AsciiChar: u8,
        },
        dwControlKeyState: DWORD,
    };

    pub const INPUT_RECORD = extern struct {
        EventType: u16,
        Event: extern union {
            KeyEvent: KEY_EVENT_RECORD,
        },
    };

    pub extern "kernel32" fn PeekConsoleInputW(hConsoleInput: HANDLE, lpBuffer: *INPUT_RECORD, nLength: DWORD, lpNumberOfEventsRead: *DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn ReadConsoleInputW(hConsoleInput: HANDLE, lpBuffer: *INPUT_RECORD, nLength: DWORD, lpNumberOfEventsRead: *DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: *u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
} else void{};

pub fn readWithTimeout(handle: std.os.windows.HANDLE, timeout_ms: i32) !?u8 {
    if (comptime builtin.os.tag != .windows) unreachable;
    const win = windows;
    const timeout: u64 = @intCast(@max(timeout_ms, 0));
    const started = win.GetTickCount64();
    var first_wait = true;

    while (true) {
        const elapsed = win.GetTickCount64() - started;
        if (!first_wait and elapsed >= timeout) return null;
        const remaining: win.DWORD = if (elapsed >= timeout) 0 else @intCast(timeout - elapsed);
        first_wait = false;
        const status = win.WaitForSingleObject(handle, remaining);
        if (status == win.WAIT_TIMEOUT) return null;
        if (status != win.WAIT_OBJECT_0) return error.ReadFailed;

        var record: win.INPUT_RECORD = undefined;
        var events_read: win.DWORD = 0;
        if (win.PeekConsoleInputW(handle, &record, 1, &events_read) == .FALSE) return error.ReadFailed;
        if (events_read == 0) continue;

        if (isReadableVtKey(record)) {
            var byte: u8 = undefined;
            var count: win.DWORD = 0;
            if (win.ReadFile(handle, &byte, 1, &count, null) == .FALSE) return error.ReadFailed;
            return if (count == 0) null else byte;
        }

        var discarded: win.INPUT_RECORD = undefined;
        if (win.ReadConsoleInputW(handle, &discarded, 1, &events_read) == .FALSE) return error.ReadFailed;
    }
}

fn isReadableVtKey(record: windows.INPUT_RECORD) bool {
    const win = windows;
    if (record.EventType != win.KEY_EVENT) return false;
    const event = record.Event.KeyEvent;
    if (event.bKeyDown == .FALSE) return false;
    if (event.uChar.UnicodeChar != 0) return true;
    return switch (event.wVirtualKeyCode) {
        win.VK_BACK,
        win.VK_TAB,
        win.VK_RETURN,
        win.VK_ESCAPE,
        win.VK_PRIOR,
        win.VK_NEXT,
        win.VK_END,
        win.VK_HOME,
        win.VK_LEFT,
        win.VK_UP,
        win.VK_RIGHT,
        win.VK_DOWN,
        win.VK_INSERT,
        win.VK_DELETE,
        win.VK_F1...win.VK_F24,
        => true,
        else => false,
    };
}

test "VT readability excludes key-up and modifier events" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win = windows;
    const key_record = struct {
        fn make(vk: u16, down: bool, ch: u16) win.INPUT_RECORD {
            return .{
                .EventType = win.KEY_EVENT,
                .Event = .{ .KeyEvent = .{
                    .bKeyDown = if (down) .TRUE else .FALSE,
                    .wRepeatCount = 1,
                    .wVirtualKeyCode = vk,
                    .wVirtualScanCode = 0,
                    .uChar = .{ .UnicodeChar = ch },
                    .dwControlKeyState = 0,
                } },
            };
        }
    };

    try std.testing.expect(!isReadableVtKey(key_record.make('A', false, 'a')));
    try std.testing.expect(!isReadableVtKey(key_record.make(0x10, true, 0)));
    try std.testing.expect(isReadableVtKey(key_record.make('A', true, 'a')));
    try std.testing.expect(isReadableVtKey(key_record.make(win.VK_UP, true, 0)));
}
