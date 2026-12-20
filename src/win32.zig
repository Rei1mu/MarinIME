//! Windows platform declarations for the IME.
//!
//! Hand-written bindings, no SDK headers. Three groups:
//!
//!   * user32 — windowing, message loop, the low-level keyboard hook, input
//!     injection and caret queries.
//!   * gdi32 — the candidate window's drawing surface (solid brushes, text).
//!   * advapi32 — the registry writes done by DllRegisterServer.
//!
//! Everything is Windows x86_64. The Win64 calling convention is the platform
//! default for `extern` functions, so no `callconv` is needed on declarations.
//! Callbacks handed *to* Windows do carry `callconv(.winapi)`.

const std = @import("std");

// ---------------------------------------------------------------------------
// Basic scalar / handle types
// ---------------------------------------------------------------------------
pub const HWND = *anyopaque;
pub const HINSTANCE = *anyopaque;
pub const HMENU = *anyopaque;
pub const HDC = *anyopaque;
pub const HFONT = *anyopaque;
pub const HGDIOBJ = *anyopaque;
pub const HBRUSH = ?*anyopaque;
pub const HCURSOR = ?*anyopaque;
pub const HICON = ?*anyopaque;
pub const HKEY = *anyopaque;

/// UINT_PTR / LONG_PTR / LONG_PTR — pointer-width on purpose. Writing them as
/// u64/i64 compiled fine on x64 but produced wrong stdcall stack sizes on x86
/// (a Win32 WPARAM is 4 bytes there, so the linker looked for
/// `_DefWindowProcW@24` while user32 exports `_DefWindowProcW@16`).
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const HRESULT = u32;
pub const S_OK: u32 = 0x0000_0000;
pub const S_FALSE: u32 = 0x0000_0001;

pub const WNDPROC = *const fn (hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) callconv(.winapi) LRESULT;

// ---------------------------------------------------------------------------
// Structures
// ---------------------------------------------------------------------------
pub const POINT = extern struct {
    x: i32,
    y: i32,
};

pub const RECT = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const HMONITOR = *anyopaque;

/// `MONITORINFO` (winuser.h). `rcWork` is the monitor's work area (excludes the
/// taskbar), which is what the candidate window must stay inside.
pub const MONITORINFO = extern struct {
    cbSize: u32,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: u32,
};

/// `MonitorFromPoint` flag: use the monitor nearest the point when the point
/// is not on any monitor (never happens for a real caret, but be safe).
pub const MONITOR_DEFAULTTONEAREST: u32 = 0x00000002;

pub const MSG = extern struct {
    hwnd: HWND,
    message: u32,
    wParam: WPARAM,
    lParam: LPARAM,
    time: u32,
    pt: POINT,
};

pub const GUID = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

pub const PAINTSTRUCT = extern struct {
    hdc: HDC,
    fErase: i32,
    rcPaint: RECT,
    fRestore: i32,
    fIncUpdate: i32,
    rgbReserved: [32]u8,
};

pub const WNDCLASSEXW = extern struct {
    cbSize: u32,
    style: u32,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32,
    cbWndExtra: i32,
    hInstance: HINSTANCE,
    hIcon: HICON,
    hCursor: HCURSOR,
    hbrBackground: HBRUSH,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: [*:0]const u16,
    hIconSm: HICON,
};

/// KBDLLHOOKSTRUCT — the lParam of a WH_KEYBOARD_LL hook callback.
pub const KBDLLHOOKSTRUCT = extern struct {
    vkCode: u32,
    scanCode: u32,
    flags: u32,
    time: u32,
    dwExtraInfo: usize,
};

/// KEYBDINPUT — the keyboard member of the INPUT union.
pub const KEYBDINPUT = extern struct {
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
    ki: KEYBDINPUT,
};

/// INPUT — 40 bytes on x64 (the union is sized by MOUSEINPUT).
pub const INPUT = extern struct {
    type_: u32,
    u: InputUnion,
};

/// BITMAPINFOHEADER — the header half of BITMAPINFO. Only the fields the tray
/// icon path needs are meaningful; the rest are zeroed.
pub const BITMAPINFOHEADER = extern struct {
    biSize: u32,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: u32,
    biSizeImage: u32,
    biXPelsPerMeter: i32,
    biYPelsPerMeter: i32,
    biClrUsed: u32,
    biClrImportant: u32,
};

/// BITMAPINFO — one colour table entry is enough: `BI_RGB` ignores it.
pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]u32,
};

/// ICONINFO — what `CreateIconIndirect` eats. `hbmMask` is 1bpp and its **set
/// bits are transparent**, so an all-zero mask means "every pixel opaque".
pub const ICONINFO = extern struct {
    fIcon: i32,
    xHotspot: u32,
    yHotspot: u32,
    hbmMask: ?*anyopaque,
    hbmColor: ?*anyopaque,
};

/// NOTIFYICONDATAW — the tray-icon payload. 976 bytes on x64; the fields past
/// `szTip` exist only so `cbSize` and the layout stay correct, and are zeroed.
pub const NOTIFYICONDATAW = extern struct {
    cbSize: u32,
    hWnd: ?HWND,
    uID: u32,
    uFlags: u32,
    uCallbackMessage: u32,
    hIcon: ?*anyopaque,
    szTip: [128]u16,
    dwState: u32,
    dwStateMask: u32,
    szInfo: [256]u16,
    uTimeout: u32,
    szInfoTitle: [64]u16,
    dwInfoFlags: u32,
    guidItem: [16]u8,
    hBalloonIcon: ?*anyopaque,
};

// ---------------------------------------------------------------------------
// Window message / style / key constants
// ---------------------------------------------------------------------------
pub const WM_DESTROY: u32 = 0x0002;
pub const WM_SIZE: u32 = 0x0005;
pub const WM_PAINT: u32 = 0x000F;
pub const WM_CLOSE: u32 = 0x0010;
pub const WM_ERASEBKGND: u32 = 0x0014;
pub const WM_QUIT: u32 = 0x0012;
pub const WM_KEYDOWN: u32 = 0x0100;
pub const WM_KEYUP: u32 = 0x0101;
pub const WM_CHAR: u32 = 0x0102;
pub const WM_TIMER: u32 = 0x0113;
pub const WM_SYSKEYDOWN: u32 = 0x0104;
/// Mouse messages — the low word of a tray callback's lParam.
pub const WM_MOUSEMOVE: u32 = 0x0200;
pub const WM_LBUTTONDOWN: u32 = 0x0201;
pub const WM_LBUTTONUP: u32 = 0x0202;
pub const WM_RBUTTONDOWN: u32 = 0x0204;
pub const WM_RBUTTONUP: u32 = 0x0205;
/// Base for private messages. The engine's tray window uses `WM_APP + 1`.
pub const WM_APP: u32 = 0x8000;

pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF_0000;
pub const WS_VISIBLE: u32 = 0x0000_0001;
pub const WS_POPUP: u32 = 0x8000_0000;
pub const WS_BORDER: u32 = 0x0080_0000;

pub const WS_EX_TOPMOST: u32 = 0x0000_0008;
pub const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
pub const WS_EX_NOACTIVATE: u32 = 0x0800_0000;

pub const SW_HIDE: i32 = 0;
pub const SW_SHOW: i32 = 5;
pub const SW_SHOWNOACTIVATE: i32 = 4;

pub const VK_BACK: u32 = 0x08;
pub const VK_TAB: u32 = 0x09;
pub const VK_RETURN: u32 = 0x0D;
pub const VK_SHIFT: u32 = 0x10;
pub const VK_CONTROL: u32 = 0x11;
pub const VK_RCONTROL: u32 = 0xA3;
pub const VK_MENU: u32 = 0x12;
pub const VK_RMENU: u32 = 0xA5;
pub const VK_ESCAPE: u32 = 0x1B;
pub const VK_SPACE: u32 = 0x20;
pub const VK_LEFT: u32 = 0x25;
pub const VK_UP: u32 = 0x26;
pub const VK_RIGHT: u32 = 0x27;
pub const VK_DOWN: u32 = 0x28;
pub const VK_0: u32 = 0x30;
pub const VK_9: u32 = 0x39;
pub const VK_A: u32 = 0x41;
pub const VK_Z: u32 = 0x5A;
/// OEM keys, US layout: `-_`, `=+`, and `'`/`"`. The last one is the pinyin
/// syllable separator (xi'an → 西安), the first two page the candidate list.
pub const VK_OEM_PLUS: u32 = 0xBB;
pub const VK_OEM_MINUS: u32 = 0xBD;
pub const VK_OEM_7: u32 = 0xDE;

/// WH_KEYBOARD_LL — a global low-level keyboard hook.
pub const WH_KEYBOARD_LL: i32 = 13;

pub const KEYEVENTF_KEYUP: u32 = 0x0002;
pub const KEYEVENTF_UNICODE: u32 = 0x0004;
pub const INPUT_KEYBOARD: u32 = 1;

pub const COINIT_APARTMENTTHREADED: u32 = 0x2;

/// PeekMessageW flags.
pub const PM_NOREMOVE: u32 = 0x0000;
pub const PM_REMOVE: u32 = 0x0001;

// ---------------------------------------------------------------------------
// GDI constants
// ---------------------------------------------------------------------------
pub const TRANSPARENT: i32 = 1;
pub const DEFAULT_CHARSET: u32 = 1;
pub const CLEARTYPE_QUALITY: u32 = 5;
pub const FW_NORMAL: i32 = 400;

pub const DT_LEFT: u32 = 0x0000;
pub const DT_RIGHT: u32 = 0x0002;
pub const DT_CENTER: u32 = 0x0001;
pub const DT_VCENTER: u32 = 0x0004;
pub const DT_SINGLELINE: u32 = 0x0020;
pub const DT_NOPREFIX: u32 = 0x0800;
pub const DT_END_ELLIPSIS: u32 = 0x8000;
/// Measure-only: DrawTextW fills the rectangle with the text's extent and
/// draws nothing. Used by the candidate window to size itself to its content.
pub const DT_CALCRECT: u32 = 0x0400;

/// `BI_RGB` — a plain bottom-up device-independent bitmap, no palette.
pub const BI_RGB: u32 = 0;
/// `DIB_RGB_COLORS` — the BITMAPINFO carries literal RGB values.
pub const DIB_RGB_COLORS: u32 = 0;
/// `SM_CXSMICON` — the tray icon width (16 at 100 % DPI).
pub const SM_CXSMICON: i32 = 49;

// ---------------------------------------------------------------------------
// Registry constants
// ---------------------------------------------------------------------------
pub const HKEY_CLASSES_ROOT: HKEY = @ptrFromInt(0x8000_0000);
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x8000_0001);
pub const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x8000_0002);
pub const KEY_WRITE: u32 = 0x20006;
pub const KEY_READ: u32 = 0x20019;
pub const REG_SZ: u32 = 1;
pub const REG_DWORD: u32 = 4;
pub const REG_OPTION_NON_VOLATILE: u32 = 0;
pub const ERROR_SUCCESS: i32 = 0;
/// `RegEnumValueW` past the last value — the normal end of a walk, not a
/// failure.
pub const ERROR_NO_MORE_ITEMS: i32 = 259;
/// `RegisterClassExW` on a class that is already registered. Not an error when
/// a second copy of the same window class is registered on purpose.
pub const ERROR_CLASS_ALREADY_EXISTS: u32 = 1410;
/// `CreateProcessW` on an executable whose manifest says
/// `requireAdministrator`, from a process that is not elevated. The caller
/// must re-launch through `ShellExecuteW("runas")`, which is what makes
/// Windows show the consent dialog.
pub const ERROR_ELEVATION_REQUIRED: u32 = 740;

// ---------------------------------------------------------------------------
// user32 — windowing and the message loop
// ---------------------------------------------------------------------------
pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi)  u16;
pub extern "user32" fn CreateWindowExW(dwExStyle: u32, lpClassName: [*:0]const u16, lpWindowName: [*:0]const u16, dwStyle: u32, x: i32, y: i32, nWidth: i32, nHeight: i32, hWndParent: ?*anyopaque, hMenu: ?*anyopaque, hInstance: HINSTANCE, lpParam: ?*anyopaque) callconv(.winapi)  HWND;
pub extern "user32" fn ShowWindow(hwnd: HWND, nCmdShow: i32) callconv(.winapi)  i32;
pub extern "user32" fn UpdateWindow(hwnd: HWND) callconv(.winapi)  i32;
/// Diagnostics only: "is this window handle still valid" and "is it on screen".
/// A TIP/candidate window that reports valid-but-invisible is a different bug
/// from one that was never created, and without these two the difference is
/// invisible from outside the process.
pub extern "user32" fn IsWindow(hwnd: ?HWND) callconv(.winapi)  i32;
pub extern "user32" fn IsWindowVisible(hwnd: HWND) callconv(.winapi)  i32;
pub extern "user32" fn GetWindowRect(hwnd: HWND, *RECT) callconv(.winapi)  i32;
pub extern "user32" fn GetMessageW(*MSG, ?*anyopaque, u32, u32) callconv(.winapi)  i32;
pub extern "user32" fn PeekMessageW(*MSG, ?*anyopaque, u32, u32, u32) callconv(.winapi)  i32;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi)  i32;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi)  LRESULT;
pub extern "user32" fn DefWindowProcW(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) callconv(.winapi)  LRESULT;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi)  void;
pub extern "user32" fn GetClientRect(hwnd: HWND, *RECT) callconv(.winapi)  i32;
pub extern "user32" fn BeginPaint(hwnd: HWND, *PAINTSTRUCT) callconv(.winapi)  HDC;
pub extern "user32" fn EndPaint(hwnd: HWND, *const PAINTSTRUCT) callconv(.winapi)  i32;
pub extern "user32" fn DestroyWindow(hwnd: HWND) callconv(.winapi)  i32;
pub extern "user32" fn InvalidateRect(hwnd: HWND, ?*const RECT, i32) callconv(.winapi)  i32;
pub extern "user32" fn MoveWindow(hwnd: HWND, x: i32, y: i32, nWidth: i32, nHeight: i32, bRepaint: i32) callconv(.winapi)  i32;
/// A window timer so the candidate window can auto-hide its 中/英 mode toast.
/// lpTimerProc is always null (WM_TIMER is dispatched through the thread's
/// message pump, which is where the TSF UI thread lives). Returns the timer
/// id on success, or 0 when one could not be created.
pub extern "user32" fn SetTimer(hwnd: ?HWND, nIDEvent: usize, uElapse: u32, lpTimerProc: ?TIMERPROC) callconv(.winapi)  usize;
pub extern "user32" fn KillTimer(hwnd: ?HWND, nIDEvent: usize) callconv(.winapi)  i32;
pub extern "user32" fn PostThreadMessageW(idThread: u32, msg: u32, wparam: WPARAM, lparam: LPARAM) callconv(.winapi)  i32;
pub extern "user32" fn GetKeyState(nVirtKey: i32) callconv(.winapi)  i16;
pub extern "user32" fn GetFocus() callconv(.winapi)  ?HWND;
pub extern "user32" fn ClientToScreen(hwnd: HWND, *POINT) callconv(.winapi)  i32;
pub extern "user32" fn GetCaretPos(*POINT) callconv(.winapi)  i32;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi)  i32;
/// Return the monitor that contains (or is nearest to) `pt`. Used to keep the
/// candidate window on the same display as the caret.
pub extern "user32" fn MonitorFromPoint(pt: POINT, flags: u32) callconv(.winapi)  HMONITOR;
/// Fill `mi` (whose `cbSize` must be set) with the monitor's rectangle and work
/// area. Returns non-zero on success.
pub extern "user32" fn GetMonitorInfoW(hmonitor: HMONITOR, mi: *MONITORINFO) callconv(.winapi)  i32;
/// Screen metrics in pixels. Used for the tray icon size.
pub extern "user32" fn GetSystemMetrics(nIndex: i32) callconv(.winapi)  i32;
/// Build an icon from a colour bitmap plus a 1bpp mask. The engine's tray
/// icon is drawn at run time (there are no resources in this project).
pub extern "user32" fn CreateIconIndirect(piconinfo: *const ICONINFO) callconv(.winapi)  ?*anyopaque;
/// A popup (context) menu. `TrackPopupMenu` needs a thread with a message
/// loop, which the engine's tray thread has.
pub extern "user32" fn CreatePopupMenu() callconv(.winapi)  HMENU;
/// `AppendMenuW` item kinds. Only string items and separators are needed.
pub const MF_STRING: u32 = 0x0000_0000;
pub const MF_SEPARATOR: u32 = 0x0000_0800;
/// `TrackPopupMenu`: return the selected command id to the caller rather than
/// posting WM_MENUCOMMAND, and treat a left click as the choosing button.
pub const TPM_RETURNCMD: u32 = 0x0000_0100;
pub const TPM_LEFTBUTTON: u32 = 0x0000_0000;
/// Add a string or separator item to a menu. `hMenuSubmenu` is null for a
/// top-level item of a popup menu.
pub extern "user32" fn AppendMenuW(hMenu: HMENU, flags: u32, id: usize, text: ?[*:0]const u16) callconv(.winapi)  i32;
/// Block until the user picks an item or dismisses the menu.
/// `TPM_RETURNCMD` hands back the chosen command id instead of posting
/// WM_MENUCOMMAND to the owner window, which is simpler for a tray icon.
pub extern "user32" fn TrackPopupMenu(hMenu: HMENU, flags: u32, x: i32, y: i32, reserve: i32, hWnd: ?HWND, prc: ?*const RECT) callconv(.winapi)  i32;
pub extern "user32" fn DestroyMenu(hMenu: HMENU) callconv(.winapi)  i32;
/// A message id that is the same in every process — the only way to hear
/// "Explorer restarted, re-add your tray icon".
pub extern "user32" fn RegisterWindowMessageW(lpString: [*:0]const u16) callconv(.winapi)  u32;
pub extern "user32" fn PostMessageW(hWnd: ?HWND, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi)  i32;

/// `TIMERPROC` — a timer callback. Dispatched by the message loop of the
/// thread that called `SetTimer`, which is what makes it safe to touch
/// per-thread state from here.
pub const TIMERPROC = *const fn (hWnd: ?HWND, uMsg: u32, idEvent: usize, dwTime: u32) callconv(.winapi) void;

/// GUITHREADINFO — the only way to read *another* application's caret.
/// `GetCaretPos` answers for the calling thread's own focus window, so from an
/// IME it always fails and the candidate window would fall back to the mouse.
pub const GUITHREADINFO = extern struct {
    cbSize: u32,
    flags: u32,
    hwndActive: HWND,
    hwndFocus: HWND,
    hwndCapture: HWND,
    hwndMenuOwner: HWND,
    hwndMoveSize: HWND,
    hwndCaret: HWND,
    rcCaret: RECT,
};

pub extern "user32" fn GetGUIThreadInfo(idThread: u32, pgui: *GUITHREADINFO) callconv(.winapi)  i32;
pub extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, lpdwProcessId: ?*u32) callconv(.winapi)  u32;
pub extern "user32" fn GetForegroundWindow() callconv(.winapi)  ?HWND;

/// A keyboard layout handle. For the preloaded layouts Windows returns a small
/// ordinal-shaped value (0x08040804 for zh-CN), not a pointer, so this is a
/// plain usize rather than an opaque pointer.
pub const HKL = usize;

pub const KLF_NOTELLSHELL: u32 = 0x00000080;

/// Loads a keyboard layout and returns its HKL, or 0 on failure. Used only
/// when registering the language profile: `RegisterProfile` wants a substitute
/// HKL so the Windows "keyboard layout" list has a real layout to point at.
/// Returns a plain `HKL` rather than `?HKL` because x86_64-win does not allow
/// non-pointer optionals as return types in extern functions; 0 means failure.
pub extern "user32" fn LoadKeyboardLayoutW(klid: [*:0]const u16, flags: u32) callconv(.winapi)  HKL;

// ---------------------------------------------------------------------------
// user32 — low-level keyboard hook and input injection
// ---------------------------------------------------------------------------
pub const LLLOWHOOKPROC = *const fn (code: i32, wparam: WPARAM, lparam: LPARAM) callconv(.winapi) LRESULT;

pub extern "user32" fn SetWindowsHookExW(idHook: i32, lpfn: LLLOWHOOKPROC, hmod: HINSTANCE, dwThreadId: u32) callconv(.winapi)  ?*anyopaque;
pub extern "user32" fn UnhookWindowsHookEx(hwHook: ?*anyopaque) callconv(.winapi)  i32;
pub extern "user32" fn CallNextHookEx(hwHook: ?*anyopaque, nCode: i32, wparam: WPARAM, lparam: LPARAM) callconv(.winapi)  LRESULT;
pub extern "user32" fn SendInput(nInputs: u32, pInputs: [*]INPUT, cbSize: c_int) callconv(.winapi)  u32;
pub extern "user32" fn GetAsyncKeyState(nVirtualKey: i32) callconv(.winapi)  i16;

// ---------------------------------------------------------------------------
// kernel32
// ---------------------------------------------------------------------------
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi)  HINSTANCE;
pub extern "kernel32" fn GetModuleFileNameW(hModule: ?HINSTANCE, lpFilename: [*]u16, nSize: u32) callconv(.winapi)  u32;
/// Windows directory without a trailing backslash (`C:\Windows`). Returns the
/// character count, or 0 on failure.
pub extern "kernel32" fn GetWindowsDirectoryW(lpBuffer: [*]u16, uSize: u32) callconv(.winapi)  u32;
pub extern "kernel32" fn GetTempPathW(nBufferLength: u32, lpBuffer: [*]u16) callconv(.winapi)  u32;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi)  u32;

// ---------------------------------------------------------------------------
// kernel32 — files, pipes, processes
// ---------------------------------------------------------------------------
pub const GENERIC_READ: u32 = 0x8000_0000;
pub const GENERIC_WRITE: u32 = 0x4000_0000;
pub const OPEN_EXISTING: u32 = 3;
pub const OPEN_ALWAYS: u32 = 4;
pub const CREATE_ALWAYS: u32 = 2;
pub const FILE_APPEND_DATA: u32 = 0x0000_0004;
pub const FILE_SHARE_READ: u32 = 0x0000_0001;
pub const FILE_SHARE_WRITE: u32 = 0x0000_0002;
pub const PIPE_ACCESS_DUPLEX: u32 = 0x0000_0003;
pub const PIPE_TYPE_MESSAGE: u32 = 0x0000_0004;
pub const PIPE_READMODE_MESSAGE: u32 = 0x0000_0002;
pub const PIPE_WAIT: u32 = 0x0000_0000;
pub const PIPE_UNLIMITED_INSTANCES: u32 = 255;
pub const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x0008_0000;
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;
/// `(HANDLE)-1`, spelled so it compiles on both x64 and x86: the literal
/// 0xFFFF_FFFF_FFFF_FFFF does not fit a 32-bit `usize`, and the x86 adapter
/// (same source, `-target x86`) failed to compile with exactly that error.
/// `maxInt(usize)` is `(HANDLE)-1` on either bitness.
pub const INVALID_HANDLE_VALUE: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

pub const ERROR_SUCCESS_LONG: i32 = 0;
pub const ERROR_FILE_NOT_FOUND: u32 = 2;
pub const ERROR_PIPE_BUSY: u32 = 231;
pub const ERROR_ACCESS_DENIED: u32 = 5;
/// Returned by `ConnectNamedPipe` when a client connected between
/// `CreateNamedPipeW` and the `ConnectNamedPipe` call. It is a success.
pub const ERROR_PIPE_CONNECTED: u32 = 535;

pub extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, openMode: u32, pipeMode: u32, maxInstances: u32, outBufSize: u32, inBufSize: u32, timeout: u32, security: ?*anyopaque) callconv(.winapi)  ?*anyopaque;
pub extern "kernel32" fn ConnectNamedPipe(pipe: *anyopaque, overlapped: ?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn DisconnectNamedPipe(pipe: *anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn SetNamedPipeHandleState(pipe: *anyopaque, mode: *u32, maxCollectionCount: ?*u32, collectDataTimeout: ?*u32) callconv(.winapi)  i32;
pub extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi)  ?*anyopaque;
pub extern "kernel32" fn ReadFile(file: *anyopaque, buf: [*]u8, toRead: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn WriteFile(file: *anyopaque, buf: [*]const u8, toWrite: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi)  i32;
/// Low 32 bits of a file's size. The user-dictionary files are a few KB, so
/// the high half is always zero and `SetFilePointer` is not needed.
pub extern "kernel32" fn GetFileSize(file: *anyopaque, high: ?*u32) callconv(.winapi)  u32;
pub extern "kernel32" fn CloseHandle(handle: ?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn GetLastError() callconv(.winapi)  u32;
/// Writes the system directory (e.g. `C:\Windows\System32`) as ANSI/UTF-8 into
/// `buf` and returns the byte count, 0 on failure. The ANSI variant is used
/// because the only consumer needs a UTF-8 string for `setSz`, and the system
/// directory is plain ASCII on every normal install.
pub extern "kernel32" fn GetSystemDirectoryA(buf: [*]u8, size: u32) callconv(.winapi)  u32;
/// Temporarily disable WOW64 file-system redirection (System32 -> SysWOW64) for
/// the current thread. Needed by the x86 adapter's icon existence probe.
/// On x64 it fails and the caller must not revert.
pub extern "kernel32" fn Wow64DisableWow64FsRedirection(old_state: *?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn Wow64RevertWow64FsRedirection(old_state: ?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi)  u32;
pub extern "kernel32" fn GetTickCount() callconv(.winapi)  u32;
pub extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, timeout: u32) callconv(.winapi)  i32;
pub extern "kernel32" fn Sleep(ms: u32) callconv(.winapi)  void;
pub extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi)  noreturn;

/// `InstallLayoutOrTip` has no import library, so it is resolved at run time
/// from `input.dll` - exactly the usage Microsoft documents for it.
pub extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi)  ?*anyopaque;
pub extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi)  ?*anyopaque;
pub extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi)  i32;

// ---------------------------------------------------------------------------
// kernel32 — module path and process creation
// ---------------------------------------------------------------------------

pub const GET_MODULE_HANDLE_EX_FLAG_PIN: u32 = 0x0000_0001;
pub const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: u32 = 0x0000_0002;
pub const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x0000_0004;

/// STARTUPINFOW, zero-filled apart from `cb` by every caller here.
/// (`cb` is left to the caller: `@sizeOf` inside the type's own declaration
/// is a circular reference, and the size differs between x86 and x64.)
pub const STARTUPINFOW = extern struct {
    cb: u32 = 0,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?*anyopaque = null,
    hStdOutput: ?*anyopaque = null,
    hStdError: ?*anyopaque = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: ?*anyopaque = null,
    hThread: ?*anyopaque = null,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};

pub extern "kernel32" fn GetModuleHandleExW(flags: u32, name_or_address: ?*const anyopaque, hmod: *?*anyopaque) callconv(.winapi)  i32;
pub extern "kernel32" fn CreateProcessW(application: ?[*:0]const u16, command: ?[*:0]u16, processAttrs: ?*anyopaque, threadAttrs: ?*anyopaque, inheritHandles: i32, flags: u32, env: ?*anyopaque, currentDir: ?[*:0]const u16, startup: *const STARTUPINFOW, info: *PROCESS_INFORMATION) callconv(.winapi)  i32;
pub extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, size: u32) callconv(.winapi)  u32;
pub extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, security: ?*anyopaque) callconv(.winapi)  i32;

// ---------------------------------------------------------------------------
// ole32 — COM runtime
// ---------------------------------------------------------------------------
pub extern "ole32" fn CoInitializeEx(pvReserved: ?*const anyopaque, dwCoInit: u32) callconv(.winapi)  HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi)  void;
/// BSTR is a length-prefixed wide string: a 4-byte byte-count in front of the
/// characters, null-terminated, allocated with the task allocator. The
/// language bar frees what GetText/GetTooltipString return with SysFreeString,
/// which frees the task allocation — so CoTaskMemAlloc is the right allocator
/// here (the bundled mingw ole32 import library exports no SysAllocString).
pub const BSTR = ?[*:0]u16;
pub extern "ole32" fn CoTaskMemAlloc(cb: usize) callconv(.winapi) ?*anyopaque;

// ---------------------------------------------------------------------------
// gdi32 — the candidate window surface
// ---------------------------------------------------------------------------
pub extern "gdi32" fn CreateSolidBrush(color: u32) callconv(.winapi)  HBRUSH;
pub extern "gdi32" fn DeleteObject(ho: ?*anyopaque) callconv(.winapi)  i32;
pub extern "gdi32" fn FillRect(hdc: HDC, lprc: *const RECT, hbr: HBRUSH) callconv(.winapi)  i32;
pub extern "gdi32" fn FrameRect(hdc: HDC, lprc: *const RECT, hbr: HBRUSH) callconv(.winapi)  i32;
pub extern "gdi32" fn SetBkMode(hdc: HDC, mode: i32) callconv(.winapi)  i32;
pub extern "gdi32" fn SetTextColor(hdc: HDC, color: u32) callconv(.winapi)  u32;
pub extern "gdi32" fn SelectObject(hdc: HDC, h: HGDIOBJ) callconv(.winapi)  HGDIOBJ;
pub extern "gdi32" fn CreateFontW(cHeight: i32, cWidth: i32, cEscapement: i32, cOrientation: i32, cWeight: i32, bItalic: u32, bUnderline: u32, bStrikeOut: u32, iCharSet: u32, iOutPrecision: u32, iClipPrecision: u32, iQuality: u32, iPitchAndFamily: u32, pszFaceName: [*:0]const u16) callconv(.winapi)  HFONT;
pub extern "gdi32" fn DrawTextW(hdc: HDC, lpchText: [*]const u16, cchText: i32, lprc: *RECT, format: u32) callconv(.winapi)  i32;

/// Memory DC + DIB section: the only way to hand-draw an icon at run time.
/// `CreateDIBSection` hands back pixel memory, so the caller can force the
/// alpha byte opaque after GDI has drawn (GDI leaves it zero).
pub extern "gdi32" fn CreateCompatibleDC(hdc: ?HDC) callconv(.winapi)  ?HDC;
pub extern "gdi32" fn DeleteDC(hdc: HDC) callconv(.winapi)  i32;
pub extern "gdi32" fn CreateDIBSection(hdc: ?HDC, pbmi: *const BITMAPINFO, usage: u32, ppvBits: *?*anyopaque, hSection: ?*anyopaque, offset: u32) callconv(.winapi)  ?*anyopaque;
/// A 1bpp bitmap with null bits comes back all-zero, i.e. "nothing
/// transparent" — exactly the mask an opaque icon wants.
pub extern "gdi32" fn CreateBitmap(nWidth: i32, nHeight: i32, nPlanes: u32, nBitCount: u32, lpBits: ?*const anyopaque) callconv(.winapi)  ?*anyopaque;

// ---------------------------------------------------------------------------
// shell32 — the notification area (tray) and elevation
// ---------------------------------------------------------------------------
pub extern "shell32" fn Shell_NotifyIconW(dwMessage: u32, lpData: *NOTIFYICONDATAW) callconv(.winapi)  i32;
/// Launch `lpFile`, asking Windows to elevate it when `lpOperation` is
/// "runas" and the caller is not elevated (a consent dialog appears).
/// Returns a value > 32 on success; anything ≤ 32 is an SE_ERR_* code.
pub extern "shell32" fn ShellExecuteW(hWnd: ?HWND, lpOperation: ?[*:0]const u16, lpFile: ?[*:0]const u16, lpParameters: ?[*:0]const u16, lpDirectory: ?[*:0]const u16, nShowCmd: i32) callconv(.winapi)  ?*anyopaque;
/// `ShellExecuteW` "the operation succeeded" floor: a return value at or
/// below this is an SE_ERR_* error code cast to a pseudo-handle.
pub const SE_ERR_SUCCESS: usize = 32;
pub const NIM_ADD: u32 = 0x0000_0000;
pub const NIM_MODIFY: u32 = 0x0000_0001;
pub const NIM_DELETE: u32 = 0x0000_0002;
pub const NIF_MESSAGE: u32 = 0x0000_0001;
pub const NIF_ICON: u32 = 0x0000_0002;
pub const NIF_TIP: u32 = 0x0000_0004;

// ---------------------------------------------------------------------------
// advapi32 — registry
// ---------------------------------------------------------------------------
pub extern "advapi32" fn RegCreateKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, reserved: u32, lpClass: ?[*:0]const u16, dwOptions: u32, samDesired: u32, lpSecurityAttributes: ?*anyopaque, phkResult: *HKEY, lpdwDisposition: ?*u32) callconv(.winapi)  i32;
pub extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: u32, samDesired: u32, phkResult: *HKEY) callconv(.winapi)  i32;
/// Enumerate the values of an open key. `lpValueName` is a UTF-16 buffer whose
/// capacity is passed in through `lpcchValueName` (excluding the terminator);
/// `lpData` receives the raw value bytes. `ERROR_NO_MORE_ITEMS` ends the walk.
pub extern "advapi32" fn RegEnumValueW(hKey: HKEY, dwIndex: u32, lpValueName: [*]u16, lpcchValueName: *u32, lpReserved: ?*u32, lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32) callconv(.winapi)  i32;
pub extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: ?[*:0]const u16, reserved: u32, dwType: u32, lpData: [*]const u8, cbData: u32) callconv(.winapi)  i32;
pub extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi)  i32;
pub extern "advapi32" fn RegDeleteTreeW(hKey: HKEY, lpSubKey: [*:0]const u16) callconv(.winapi)  i32;
pub extern "advapi32" fn RegDeleteKeyValueW(hKey: HKEY, lpSubKey: ?[*:0]const u16, lpValueName: [*:0]const u16) callconv(.winapi)  i32;
/// Deletes a key only when it has no subkeys (fails otherwise). That failure is
/// the point: see deleteKeyIfEmpty in tsf_dll.zig, which uses it to drop an
/// empty shared category parent without touching one another TIP still owns.
pub extern "advapi32" fn RegDeleteKeyW(hKey: HKEY, lpSubKey: [*:0]const u16) callconv(.winapi)  i32;

// ---------------------------------------------------------------------------
// advapi32 — token elevation ("am I running elevated?")
// ---------------------------------------------------------------------------
//
// The engine's manifest demands administrator rights. Once it is running there
// is no cheap way to tell from outside, and it matters: an elevated engine must
// not honour its idle self-exit, because every restart costs the user a UAC
// dialog. So the engine asks about its own token.
pub const TOKEN_QUERY: u32 = 0x0000_0008;
/// `TOKEN_INFORMATION_CLASS` member for `TOKEN_ELEVATION`.
pub const TokenElevation: u32 = 20;

/// `TOKEN_ELEVATION`: a single BOOL-like DWORD. Present on Windows Vista+,
/// which is the oldest OS this project targets.
pub const TOKEN_ELEVATION = extern struct {
    TokenIsElevated: u32,
};

pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi)  ?*anyopaque;
pub extern "advapi32" fn OpenProcessToken(process: ?*anyopaque, desiredAccess: u32, token: *?*anyopaque) callconv(.winapi)  i32;
pub extern "advapi32" fn GetTokenInformation(token: ?*anyopaque, infoClass: u32, info: ?*anyopaque, infoLen: u32, retLen: ?*u32) callconv(.winapi)  i32;

/// True when this process holds an elevated token. Any failure along the way
/// answers "no": the caller only uses this to decide whether it is safe to
/// exit, and a wrong "no" merely restores the old behaviour.
pub fn isElevated() bool {
    var token: ?*anyopaque = null;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return false;
    defer _ = CloseHandle(token);
    var info = TOKEN_ELEVATION{ .TokenIsElevated = 0 };
    var got: u32 = 0;
    if (GetTokenInformation(token, TokenElevation, &info, @sizeOf(TOKEN_ELEVATION), &got) == 0) return false;
    return info.TokenIsElevated != 0;
}

// ---------------------------------------------------------------------------
// advapi32 — security descriptors
// ---------------------------------------------------------------------------
//
// Needed because the engine runs elevated: the descriptor a High-integrity
// process applies to a new named pipe by default only admits High callers, and
// the object's integrity label makes a Medium writer fail with
// ERROR_ACCESS_DENIED (5). Every TSF host is Medium, so the pipe has to be
// created with an explicit descriptor instead. See pipe.zig.
pub const SDDL_REVISION_1: u32 = 1;

pub const SECURITY_ATTRIBUTES = extern struct {
    nLength: u32,
    lpSecurityDescriptor: ?*anyopaque,
    bInheritHandle: i32,
};

/// Parse an SDDL string into a self-relative security descriptor allocated
/// with LocalAlloc. Release it with `LocalFree`.
pub extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl: [*:0]const u16, revision: u32, sd: *?*anyopaque, sdSize: ?*u32) callconv(.winapi)  i32;
pub extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi)  ?*anyopaque;

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

/// Build a NUL-terminated UTF-16 literal at comptime.
pub const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Build a COLORREF from 8-bit components. COLORREF is `0x00BBGGRR`, so
/// writing the literals by hand swaps red and blue — which is exactly how the
/// tray icon ended up orange the first time.
pub fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

/// Convert UTF-8 to UTF-16 into `dest`, returning the code-unit count. Returns
/// 0 when the input does not fit.
pub fn toUtf16(dest: []u16, utf8: []const u8) usize {
    return std.unicode.utf8ToUtf16Le(dest, utf8) catch 0;
}

/// Send one Unicode code point to the focused window.
pub fn sendUnicode(cp: u32) void {
    var down: INPUT = std.mem.zeroes(INPUT);
    down.type_ = INPUT_KEYBOARD;
    down.u.ki.wVk = 0;
    down.u.ki.wScan = @intCast(cp);
    down.u.ki.dwFlags = KEYEVENTF_UNICODE;
    var up = down;
    up.u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    var arr = [2]INPUT{ down, up };
    _ = SendInput(2, &arr, @sizeOf(INPUT));
}

/// Send a whole UTF-8 string as Unicode input events.
pub fn sendUtf8(text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) {
        const cp = std.unicode.utf8Decode(text[i..]) catch {
            i += 1;
            continue;
        };
        sendUnicode(cp);
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
}

// ---------------------------------------------------------------------------
// Module path
// ---------------------------------------------------------------------------

/// Backing store for `modulePathOf`. The returned slice is valid until the
/// next call, so callers must copy or consume it immediately.
var g_module_path: [1024]u8 = undefined;

/// Absolute path (UTF-8) of the module that contains `address`.
///
/// This is the only correct way to locate a DLL from inside itself:
/// `GetModuleFileNameW(null, …)` resolves to the *host executable's* image,
/// so a TSF DLL registered that way writes `regsvr32.exe` into
/// `InprocServer32` and never loads again.
///
/// Pass the address of any function defined in the calling module:
/// `win32.modulePathOf(@ptrCast(&someFn))`.
pub fn modulePathOf(address: *const anyopaque) []const u8 {
    var hmod: ?*anyopaque = null;
    const flags = GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT;
    if (GetModuleHandleExW(flags, address, &hmod) == 0) return "";
    var wbuf: [1024]u16 = undefined;
    const n = GetModuleFileNameW(hmod, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return "";
    const len = std.unicode.utf16LeToUtf8(&g_module_path, wbuf[0..n]) catch return "";
    return g_module_path[0..len];
}

/// Directory part of a Windows path, without the trailing separator.
pub fn dirOf(path: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfAny(u8, path, "\\/") orelse return "";
    return path[0..cut];
}
