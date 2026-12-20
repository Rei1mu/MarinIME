//! Standalone global IME: a WH_KEYBOARD_LL hook is the single keyboard driver.
//! It accumulates a composition buffer, runs the active converter, drives the
//! shared GDI candidate window, and commits the chosen text into the
//! foreground application with SendInput (the TSF DLL stays dormant).
//!
//! Keys (buffer inactive): letters start the buffer. Any other key passes
//! through untouched.
//! Keys (buffer active): letters extend it; Backspace deletes; Space/Enter/Tab
//! commit the selected candidate (or the raw buffer when nothing matches);
//! a digit 1-9 commits that candidate; Up/Down navigate; Esc cancels; any
//! other key commits first, then passes itself through. Ctrl/Alt pass
//! everything through so the user's shortcuts keep working; Ctrl+Shift+Esc
//! exits the IME.
const std = @import("std");
const builtin = @import("builtin");
const win32 = @import("win32.zig");
const winapi = @import("winapi.zig");
const cw = @import("candidate_window.zig");
const conv = @import("converter.zig");
const log = @import("log.zig");
const english = @import("language/english.zig");
const chinese = @import("language/chinese.zig");
const japanese = @import("language/japanese.zig");

pub const is_windows = builtin.os.tag == .windows;

/// Which language the IME starts with.
pub const Lang = enum { en, zh, ja };

// ---------------------------------------------------------------------------
// IME state (module-global: the low-level hook is a context-less callback).
// ---------------------------------------------------------------------------

const MAX_BUF: usize = 128;
const MAX_CAND: usize = 16;
const MAX_TEXT: usize = 64;

const State = struct {
    window: ?*cw.App,
    hook: winapi.HHOOK,
    conv: ?*conv.Converter,
    en: ?*conv.Converter,
    zh: ?*conv.Converter,
    ja: ?*conv.Converter,
    buffer: [MAX_BUF]u8,
    buffer_len: usize,
    // Candidate pool owned by the IME so the window always reads live memory
    // (chinese/japanese candidate texts live in a converter arena that is
    // reset on every convert).
    pool: [MAX_CAND][MAX_TEXT]u8,
    lens: [MAX_CAND]usize,
    count: usize,
    page: usize = 0,
    view: [MAX_CAND][]const u8,
};

var state: State = .{
    .window = null,
    .hook = null,
    .conv = null,
    .en = null,
    .zh = null,
    .ja = null,
    .buffer = undefined,
    .buffer_len = 0,
    .pool = undefined,
    .lens = undefined,
    .count = 0,
    .page = 0,
    .view = undefined,
};

// Arena used to run each convert; reset between calls.
var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn bufferSlice() []u8 {
    return state.buffer[0..state.buffer_len];
}

/// Append one lowercase letter to the buffer (drops it when full).
fn appendBuffer(c: u8) void {
    if (state.buffer_len < MAX_BUF) {
        state.buffer[state.buffer_len] = c;
        state.buffer_len += 1;
        state.page = 0; // a new reading starts on the first page
    }
}

/// Which absolute candidate index a digit key picks, given the current page.
/// `1` means the first row on screen (page + 1), `9` the ninth. Returns null
/// when the row is past the end of the list, so a dead digit is a no-op.
fn commitIndexForDigit(vk: u32, page: usize, count: usize) ?usize {
    if (vk < '1' or vk > '9') return null;
    const i = page + (vk - '1');
    return if (i < count) i else null;
}

/// True when `vk` is a key the IME handles while the buffer is active (and the
/// window should not receive it). Pure.
fn isBufferControlKey(vk: u32) bool {
    return vk == win32.VK_BACK or
        vk == win32.VK_SPACE or
        vk == win32.VK_RETURN or
        vk == win32.VK_TAB or
        vk == win32.VK_ESCAPE or
        vk == win32.VK_UP or
        vk == win32.VK_DOWN or
        (vk >= '1' and vk <= '9');
}

/// Screen position of the foreground window's caret, if it has one.
///
/// `GetCaretPos` is a per-thread query: from another process it answers about
/// the *calling* thread's focus window, which an IME does not own, so it always
/// fails. `GetGUIThreadInfo` is the cross-process equivalent.
fn caretScreenPos(out: *win32.POINT) bool {
    const fg = win32.GetForegroundWindow() orelse return false;
    const tid = win32.GetWindowThreadProcessId(fg, null);
    if (tid == 0) return false;

    var info: win32.GUITHREADINFO = std.mem.zeroes(win32.GUITHREADINFO);
    info.cbSize = @sizeOf(win32.GUITHREADINFO);
    if (win32.GetGUIThreadInfo(tid, &info) == 0) return false;
    // win32.HWND is non-optional here, so "no caret" is a null pointer value.
    if (@intFromPtr(info.hwndCaret) == 0) return false;

    out.* = .{ .x = info.rcCaret.left, .y = info.rcCaret.bottom };
    return win32.ClientToScreen(info.hwndCaret, out) != 0;
}

/// Park the candidate window just under the focused window's caret, falling
/// back to the mouse position when the host exposes no caret.
fn positionWindow() void {
    if (!is_windows) return;
    const w = state.window orelse return;
    var pt = win32.POINT{ .x = 0, .y = 0 };
    if (caretScreenPos(&pt)) {
        w.set_position(pt.x, pt.y + 20);
        return;
    }
    if (win32.GetCursorPos(&pt) != 0) w.set_position(pt.x, pt.y + 20);
}

/// Re-run the active converter over the buffer, copy the top candidates into
/// the IME-owned pool, and show or hide the window accordingly.
fn recompute() void {
    state.count = 0;
    const conv_ptr = state.conv orelse return;
    _ = arena.reset(.free_all);

    var n: usize = 0;
    if (conv_ptr.convert(arena.allocator(), bufferSlice())) |list_value| {
        var list = list_value;
        n = @min(MAX_CAND, list.items.len);
        for (0..n) |i| {
            const t = list.items[i].text;
            const len = @min(MAX_TEXT, t.len);
            @memcpy(state.pool[i][0..len], t[0..len]);
            state.lens[i] = len;
            state.view[i] = state.pool[i][0..len];
        }
        list.deinit(arena.allocator());
        log.write("ime.recompute '{s}' -> {d} candidates", .{ bufferSlice(), n });
    } else |err| {
        log.write("ime.recompute '{s}' convert FAILED err={s}", .{ bufferSlice(), @errorName(err) });
    }

    // 一个候选都没有的时候，仍然把原始输入当成唯一一项显示出来。
    //
    // 这一步是「候选框看不见」的直接解药：独立模式下按键会被钩子吞掉，
    // 如果此时窗口也藏着，用户屏幕上就完全没有任何反馈 —— 看起来就是输入法
    // 死了。显示 "1.nihao" 既证明了 IME 在工作，也让空格提交原始字母这条路
    // 变得可见。
    if (n == 0) {
        const buf = bufferSlice();
        if (buf.len == 0) {
            state.window.?.hide();
            return;
        }
        const len = @min(MAX_TEXT, buf.len);
        @memcpy(state.pool[0][0..len], buf[0..len]);
        state.lens[0] = len;
        state.view[0] = state.pool[0][0..len];
        n = 1;
        log.write("ime.recompute '{s}' -> showing raw buffer", .{buf});
    }

    state.count = n;
    // Show only the current page; the window numbers rows from `page + 1`.
    repaintPage();
}

/// Commit the selected candidate (or candidate `index`), falling back to the
/// raw buffer when nothing matches, then reset the buffer and hide the window.
fn commit(index: ?usize) void {
    const conv_ptr = state.conv;
    var text: ?[]const u8 = null;
    if (index) |i| {
        if (i < state.count) text = state.view[i];
    } else if (state.count > 0) {
        text = state.window.?.selected_text();
    }
    if (text) |t| {
        if (conv_ptr) |c| c.learn(t);
        winapi.sendUtf8(t);
    } else if (state.buffer_len > 0) {
        winapi.sendUtf8(bufferSlice());
    }
    resetBuffer();
}

/// Clear the buffer and hide the window.
fn resetBuffer() void {
    state.buffer_len = 0;
    state.count = 0;
    state.window.?.hide();
}

/// Post WM_QUIT to this thread so the message pump (run) exits.
fn quitIms() void {
    const tid = winapi.GetCurrentThreadId();
    _ = winapi.PostThreadMessageW(tid, win32.WM_QUIT, 0, 0);
}

/// Show the previous page of candidates, if any.
fn pageUp() void {
    if (state.count == 0) return;
    if (state.page >= cw.PAGE_ROWS) state.page -= cw.PAGE_ROWS;
    repaintPage();
}

/// Show the next page of candidates, if any.
fn pageDown() void {
    if (state.count == 0) return;
    const end = @min(state.page + cw.PAGE_ROWS, state.count);
    if (end < state.count) state.page = end;
    repaintPage();
}

/// Push the current page (one PAGE_ROWS slice of the list) to the window.
fn repaintPage() void {
    if (state.count == 0) return;
    const w = state.window orelse return;
    const start = @min(state.page, state.count);
    const end = @min(start + cw.PAGE_ROWS, state.count);
    // `view[0..count]` is the full candidate list; show just this page with a
    // base index so the painted numbers continue across pages (11. 12. …).
    w.set_candidates_at(state.view[start..end], start, bufferSlice());
    w.select(0);
    positionWindow();
    w.show();
}

/// Handle one key-down. Returns true when the IME consumed the key (the hook
/// must not forward it to the foreground app).
fn handleKeyDown(vk: u32) bool {
    const ctrl = @as(i32, winapi.GetAsyncKeyState(win32.VK_CONTROL)) & 0x8000 != 0;
    const alt = @as(i32, winapi.GetAsyncKeyState(win32.VK_MENU)) & 0x8000 != 0;
    const shift = @as(i32, winapi.GetAsyncKeyState(win32.VK_SHIFT)) & 0x8000 != 0;

    // Quit hotkey: Ctrl+Shift+Esc.
    if (ctrl and shift and vk == win32.VK_ESCAPE) {
        quitIms();
        return true;
    }
    // Ctrl alone cycles which text the gloss line shows (原文 → 英文 → 日文 →
    // 原文) while the window is up; any other Ctrl/Alt combo belongs to the user.
    if (ctrl) {
        if (vk == win32.VK_CONTROL and state.buffer_len > 0) {
            if (state.window) |w| {
                w.cycleGloss();
                return true;
            }
        }
        return false;
    }
    if (alt) return false;

    // A letter always starts or extends the buffer (lowercased).
    if (vk >= 'A' and vk <= 'Z') {
        appendBuffer(@as(u8, @intCast(vk + 32)));
        recompute();
        return true;
    }

    const active = state.buffer_len > 0;
    if (!active) return false; // Empty buffer, non-letter: pass through.

    // Buffer is active.
    switch (vk) {
        win32.VK_BACK => {
            if (state.buffer_len > 0) {
                state.buffer_len -= 1;
                state.page = 0;
                recompute();
            }
            return true;
        },
        win32.VK_SPACE, win32.VK_RETURN, win32.VK_TAB => {
            commit(null);
            return true;
        },
        win32.VK_ESCAPE => {
            resetBuffer();
            return true;
        },
        win32.VK_UP => {
            state.window.?.navigate(-1);
            return true;
        },
        win32.VK_DOWN => {
            state.window.?.navigate(1);
            return true;
        },
        // `-` / `=` page through the candidate list when the engine answered with
        // more than one page. They never commit: falling off the switch would have
        // committed the buffer and closed the window, which is the "press + then
        // space and it exits" bug.
        win32.VK_OEM_MINUS => {
            pageUp();
            return true;
        },
        win32.VK_OEM_PLUS => {
            pageDown();
            return true;
        },
        '1'...'9' => {
            // The digit picks the row on the *current page* (rows are numbered from
            // `page + 1` in the window), so it always matches what is on screen.
            if (commitIndexForDigit(vk, state.page, state.count)) |i| commit(i);
            return true;
        },
        else => {
            // Other key while active: commit the current candidates first, then
            // let the key through. A bare `=` (no Shift) is VM_OEM_PLUS only on
            // some layouts; the switch above already catches the common cases, but
            // if anything slips through here it still must not close the window
            // without committing first.
            commit(null);
            return false;
        },
    }
}

/// The low-level hook callback. Signature must match winapi.HOOKPROC exactly.
fn hookProc(code: i32, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    log.write("ime.hook enter code={d} wm=0x{x}", .{ code, wparam });
    if (code >= 0 and (wparam == win32.WM_KEYDOWN or wparam == win32.WM_SYSKEYDOWN)) {
        const kbd = @as(*const win32.KBDLLHOOKSTRUCT, @ptrFromInt(@as(usize, @bitCast(lparam))));
        const consumed = handleKeyDown(kbd.vkCode);
        log.write("ime.key vk=0x{x} consumed={d} buf='{s}' n={d}", .{
            kbd.vkCode,
            @intFromBool(consumed),
            bufferSlice(),
            state.count,
        });
        if (consumed) return 1; // swallow
    }
    return winapi.CallNextHookEx(null, code, wparam, lparam);
}

// ---------------------------------------------------------------------------
// Public lifecycle
// ---------------------------------------------------------------------------

/// Create the three converters, open the (hidden) candidate window, and
/// install the global low-level keyboard hook. The caller must run() next.
pub fn install(lang: Lang, alloc: std.mem.Allocator) !void {
    if (!is_windows) return error.NotWindows;
    log.write("ime.install start lang={s}", .{@tagName(lang)});
    state.en = try english.make(alloc);
    state.zh = try chinese.make(alloc);
    state.ja = try japanese.make(alloc);
    state.conv = switch (lang) {
        .en => state.en.?,
        .zh => state.zh.?,
        .ja => state.ja.?,
    };
    state.window = try cw.open(alloc);
    const h = winapi.SetWindowsHookExW(
        win32.WH_KEYBOARD_LL,
        hookProc,
        null,
        0,
    );
    if (h == null) {
        log.write("ime.install SetWindowsHookExW FAILED err={d}", .{win32.GetLastError()});
        state.window.?.close();
        state.window.?.destroy();
        state.en.?.destroy();
        state.zh.?.destroy();
        state.ja.?.destroy();
        return error.HookInstallFailed;
    }
    state.hook = h;
    log.write("ime.install ok hook={x}", .{@intFromPtr(h)});
}

/// Pump messages until WM_QUIT (the candidate window paints here; the hook
/// delivers keys into the same queue).
pub fn run() !void {
    log.write("ime.run pumping tid={d}", .{winapi.GetCurrentThreadId()});
    var msg: win32.MSG = undefined;
    while (win32.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
    log.write("ime.run loop exited", .{});
}

/// Remove the hook, destroy the window and converters. Call after run()
/// returns.
pub fn shutdown() void {
    if (state.hook) |h| _ = winapi.UnhookWindowsHookEx(h);
    if (state.window) |w| {
        w.close();
        w.destroy();
    }
    if (state.en) |e| e.destroy();
    if (state.zh) |z| z.destroy();
    if (state.ja) |j| j.destroy();
    state.hook = null;
    state.window = null;
    state.conv = null;
    state.en = null;
    state.zh = null;
    state.ja = null;
    state.buffer_len = 0;
    state.count = 0;
}

// ---------------------------------------------------------------------------
// Tests (pure logic only; the hook/window paths need a Windows display).
// ---------------------------------------------------------------------------

test "commitIndexForDigit maps rows on the current page" {
    try std.testing.expectEqual(@as(?usize, 0), commitIndexForDigit('1', 0, 5));
    try std.testing.expectEqual(@as(?usize, 4), commitIndexForDigit('5', 0, 5));
    try std.testing.expectEqual(@as(?usize, null), commitIndexForDigit('9', 0, 5)); // past end
    // Page 2 starts at row 10, so '1' picks candidate 9 (the tenth).
    try std.testing.expectEqual(@as(?usize, 9), commitIndexForDigit('1', 9, 12));
    try std.testing.expectEqual(@as(?usize, null), commitIndexForDigit('0', 0, 5));
    try std.testing.expectEqual(@as(?usize, null), commitIndexForDigit('a', 0, 5));
    try std.testing.expectEqual(@as(?usize, null), commitIndexForDigit('1', 0, 0));
}

test "isBufferControlKey covers the handled keys" {
    try std.testing.expect(isBufferControlKey(win32.VK_BACK));
    try std.testing.expect(isBufferControlKey(win32.VK_SPACE));
    try std.testing.expect(isBufferControlKey(win32.VK_RETURN));
    try std.testing.expect(isBufferControlKey(win32.VK_TAB));
    try std.testing.expect(isBufferControlKey(win32.VK_ESCAPE));
    try std.testing.expect(isBufferControlKey(win32.VK_UP));
    try std.testing.expect(isBufferControlKey(win32.VK_DOWN));
    try std.testing.expect(isBufferControlKey('1'));
    try std.testing.expect(isBufferControlKey('9'));
    try std.testing.expect(isBufferControlKey(win32.VK_OEM_PLUS));
    try std.testing.expect(isBufferControlKey(win32.VK_OEM_MINUS));
    try std.testing.expect(!isBufferControlKey('a'));
    try std.testing.expect(!isBufferControlKey('.'));
}

test "pageUp/pageDown clamp to the candidate range" {
    // These must not overflow/underflow and must never close the window: the
    // old fall-through committed the buffer and looked like a crash.
    state.count = 20;
    state.page = 0;
    pageUp();
    try std.testing.expectEqual(@as(usize, 0), state.page);
    pageDown();
    try std.testing.expect(state.page == cw.PAGE_ROWS);
    pageDown();
    try std.testing.expect(state.page == 2 * cw.PAGE_ROWS);
    pageDown(); // already on the last page
    try std.testing.expect(state.page == @min(3 * cw.PAGE_ROWS, 20));
}

test "appendBuffer lowercases and appends; backspace removes" {
    const saved_len = state.buffer_len;
    state.buffer_len = 0;
    appendBuffer('h');
    appendBuffer('e');
    appendBuffer('l');
    try std.testing.expectEqualStrings("hel", std.mem.sliceTo(&state.buffer, 0));
    state.buffer_len -= 1;
    try std.testing.expectEqualStrings("he", std.mem.sliceTo(&state.buffer, 0));
    state.buffer_len = saved_len;
}
