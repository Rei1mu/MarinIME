//! Minimal Win32 FFI surface used by the IME core, hook and (later) window.
const std = @import("std");

// ---- Basic Windows types ----
pub const HHOOK = ?*anyopaque;
pub const HOOK = ?*anyopaque;
pub const HMODULE = ?*anyopaque;
pub const HWND = ?*anyopaque;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const BOOL = i32;
pub const DWORD = u32;
pub const WORD = u16;
pub const BYTE = u8;

// ---- Hook ids ----
pub const WH_KEYBOARD_LL: i32 = 13;

// ---- Window messages (low-level key events) ----
pub const WM_KEYDOWN: WPARAM = 0x0100;
pub const WM_KEYUP: WPARAM = 0x0101;
pub const WM_SYSKEYDOWN: WPARAM = 0x0104;
pub const WM_QUIT: u32 = 0x0012;

// ---- Virtual keys ----
pub const VK_BACK: WORD = 0x08;
pub const VK_TAB: WORD = 0x09;
pub const VK_RETURN: WORD = 0x0D;
pub const VK_SHIFT: WORD = 0x10;
pub const VK_CONTROL: WORD = 0x11;
pub const VK_MENU: WORD = 0x12;
pub const VK_SPACE: WORD = 0x20;
pub const VK_ESCAPE: WORD = 0x1B;
pub const VK_OEM_1: WORD = 0xBA; // ; :
pub const VK_OEM_PLUS: WORD = 0xBB; // = +
pub const VK_OEM_4: WORD = 0xDB; // [ {
pub const VK_OEM_5: WORD = 0xDC; // \ |
pub const VK_OEM_6: WORD = 0xDD; // ] }
pub const VK_OEM_7: WORD = 0xDE; // ' "
pub const VK_OEM_COMMA: WORD = 0xBC; // , <
pub const VK_OEM_MINUS: WORD = 0xBD; // - _
pub const VK_OEM_PERIOD: WORD = 0xBE; // . >
pub const VK_OEM_2: WORD = 0xBF; // / ?
pub const VK_NUMPAD0: WORD = 0x60;
pub const VK_NUMPAD1: WORD = 0x61;
pub const VK_NUMPAD2: WORD = 0x62;
pub const VK_NUMPAD3: WORD = 0x63;
pub const VK_NUMPAD4: WORD = 0x64;
pub const VK_NUMPAD5: WORD = 0x65;
pub const VK_NUMPAD6: WORD = 0x66;
pub const VK_NUMPAD7: WORD = 0x67;
pub const VK_NUMPAD8: WORD = 0x68;
pub const VK_NUMPAD9: WORD = 0x69;

pub fn isAsciiAlphabet(vk: WORD) bool {
    return vk >= 'A' and vk <= 'Z';
}
pub fn isAsciiPunct(vk: WORD) bool {
    return (vk >= VK_OEM_1 and vk <= VK_OEM_PERIOD) or (vk >= VK_NUMPAD0 and vk <= VK_NUMPAD9);
}
pub fn isDigitKey(vk: WORD) bool {
    return (vk >= '0' and vk <= '9') or (vk >= VK_NUMPAD0 and vk <= VK_NUMPAD9);
}
// Map a digit VK to '0'..'9' (both top row and numpad).
pub fn digitOf(vk: WORD) ?u8 {
    if (vk >= '0' and vk <= '9') return vk & 0x7F;
    if (vk >= VK_NUMPAD0 and vk <= VK_NUMPAD9) return ('0' + (vk - VK_NUMPAD0));
    return null;
}

// ---- Hook API (user32) ----
pub const KBDLLHOOKSTRUCT = extern struct {
    vkCode: u32,
    scanCode: u32,
    flags: u32,
    time: u32,
    dwExtraInfo: usize,
};

pub extern "user32" fn SetWindowsHookExW(
    idHook: i32,
    lpfn: *const anyopaque,
    hMod: HMODULE,
    dwThreadId: u32,
) callconv(.winapi)  HOOK;

pub extern "user32" fn UnhookWindowsHookEx(hhk: HOOK) callconv(.winapi)  BOOL;
pub extern "user32" fn CallNextHookEx(hhk: HOOK, nCode: i32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi)  LRESULT;
pub extern "user32" fn GetAsyncKeyState(vk: WORD) callconv(.winapi)  i16;
pub extern "user32" fn GetForegroundWindow() callconv(.winapi)  HWND;
pub extern "user32" fn PostThreadMessageW(id: u32, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi)  BOOL;
pub extern "user32" fn GetCurrentThreadId() callconv(.winapi)  u32;
pub extern "user32" fn GetThreadId(thread: ?*anyopaque) callconv(.winapi)  u32;
pub extern "user32" fn GetMessageW(
    lpMsg: *MSG,
    hwnd: HWND,
    wMsgFilterMin: u32,
    wMsgFilterMax: u32,
) callconv(.winapi)  i32;
pub extern "user32" fn TranslateMessage(lpMsg: *MSG) callconv(.winapi)  BOOL;
pub extern "user32" fn DispatchMessageW(lpMsg: *MSG) callconv(.winapi)  LRESULT;
pub extern "user32" fn PeekMessageW(
    lpMsg: *MSG,
    hwnd: HWND,
    wMsgFilterMin: u32,
    wMsgFilterMax: u32,
    wRemoveMsg: u32,
) callconv(.winapi)  i32;

pub const MSG = extern struct {
    hwnd: HWND,
    message: u32,
    wParam: WPARAM,
    lParam: LPARAM,
    time: u32,
    pt: POINT,
};

pub const POINT = extern struct {
    x: i32,
    y: i32,
};

// ---- SendInput (user32) ----
pub const INPUT_KEYBOARD: DWORD = 1;
pub const KEYEVENTF_KEYUP: DWORD = 0x0002;
pub const KEYEVENTF_UNICODE: DWORD = 0x0004;

pub const KBDINPUT = extern struct {
    wVk: u16,
    wScan: u16,
    dwFlags: u32,
    time: u32,
    dwExtraInfo: usize,
};

pub const MOUSEINPUT = extern struct {
    dx: i32,
    dy: i32,
    mouseData: u32,
    dwFlags: u32,
    time: u32,
    dwExtraInfo: usize,
};

pub const HARDWAREINPUT = extern struct {
    uMsg: u32,
    wParamL: u16,
    wParamH: u16,
};

pub const InputUnion = extern union {
    mi: MOUSEINPUT,
    hi: HARDWAREINPUT,
    ki: KBDINPUT,
};

pub const INPUT = extern struct {
    _type: u32,
    u: InputUnion,
};

pub extern "user32" fn SendInput(nInputs: u32, pInputs: [*]INPUT, cbInput: i32) callconv(.winapi)  u32;

// Send one virtual key down/up.
pub fn sendVk(vk: u16, up: bool) void {
    var inp: INPUT = undefined;
    inp._type = INPUT_KEYBOARD;
    inp.u.ki.wVk = vk;
    inp.u.ki.wScan = 0;
    inp.u.ki.dwFlags = if (up) KEYEVENTF_KEYUP else 0;
    inp.u.ki.time = 0;
    inp.u.ki.dwExtraInfo = 0;
    _ = SendInput(1, &inp, @sizeOf(INPUT));
}

// Send a Unicode code point via KEYEVENTF_UNICODE (wScan carries the char).
pub fn sendUnicode(cp: u32) void {
    var down: INPUT = undefined;
    down._type = INPUT_KEYBOARD;
    down.u.ki.wVk = 0;
    down.u.ki.wScan = @intCast(cp);
    down.u.ki.dwFlags = KEYEVENTF_UNICODE;
    down.u.ki.time = 0;
    down.u.ki.dwExtraInfo = 0;
    var up: INPUT = undefined;
    up = down;
    up.u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    var arr = [2]INPUT{ down, up };
    _ = SendInput(2, &arr, @sizeOf(INPUT));
}

// Send a whole UTF-8 string as Unicode events.
pub fn sendUtf8(text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) {
        const cp = std.unicode.utf8Decode(text[i..]) catch continue;
        sendUnicode(cp);
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch break;
    }
}
