//! Opt-in file log for the in-proc TIP.
//!
//! A keyboard TIP runs inside the host application, so there is no console and
//! no debugger to attach to. When "typing does nothing" the only way to tell
//! "the service was never activated" apart from "it was activated but the
//! conversion failed" is a trace written from inside the DLL.
//!
//! Logging is **off by default** and toggled by a marker file. Two marker
//! locations are accepted, either one is enough:
//!
//!     <dll dir>\marin_debug.on                    (created by register.ps1)
//!     %LOCALAPPDATA%\MarinIME\marin_debug.on     (per-user, no admin needed)
//!
//! Deleting the markers stops logging without a rebuild or a reload, which
//! matters because reloading needs an elevated shell.
//!
//! **The log file always lands in `%LOCALAPPDATA%\MarinIME\marin_debug.log`,
//! never next to the DLL.** The installed copy lives under `C:\Program Files`,
//! where BUILTIN\Users holds only ReadAndExecute — a normal host process
//! (VS Code, Explorer, a browser) cannot open a log file there, and the append
//! fails silently. The first version of this module wrote next to the DLL and
//! therefore only ever recorded the elevated regsvr32 run; every keystroke
//! trace from real applications was dropped on the floor. LOCALAPPDATA is
//! writable by the same user every host process runs as.

const std = @import("std");
const win32 = @import("win32.zig");

var checked: bool = false;
var active: bool = false;

/// Resolved log file path (UTF-8), filled once by `init`.
var log_path_utf8: [1024]u8 = undefined;
var log_path_len: usize = 0;

/// Fallback log file path: `%TEMP%\MarinIME\marin_debug.log`, filled once by
/// `init`. Chromium renderer processes (VS Code) run with a stripped
/// environment, so `GetEnvironmentVariableW("LOCALAPPDATA")` can fail there.
/// The old fallback was the DLL directory, which lives under
/// `C:\Program Files` — a normal host process cannot create a file there, so
/// every trace line from such hosts was dropped on the floor and the log
/// looked "empty" while the DLL was in fact loaded and answering.
/// `%TEMP%` resolves through `GetTempPathW`, which does not depend on the
/// environment block at all.
var temp_path_utf8: [1024]u8 = undefined;
var temp_path_len: usize = 0;

/// Path scratch space. One log line is formatted here and written in a single
/// `WriteFile`, so concurrent keystrokes cannot interleave inside a line.
var line_buf: [512]u8 = undefined;

fn toWide(buf: []u16, s: []const u8) [:0]const u16 {
    const n = win32.toUtf16(buf[0 .. buf.len - 1], s);
    buf[n] = 0;
    return buf[0..n :0];
}

/// Does the file at `path` exist? Read-only access is enough to answer that.
fn fileExists(utf8: []const u8) bool {
    var wide: [1024]u16 = undefined;
    const w = toWide(&wide, utf8);
    if (w.len == 0) return false;
    const h = win32.CreateFileW(
        w.ptr,
        win32.GENERIC_READ,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (h == null or h.? == win32.INVALID_HANDLE_VALUE) return false;
    _ = win32.CloseHandle(h.?);
    return true;
}

/// `%LOCALAPPDATA>\MarinIME` if the variable resolves, else null. The returned
/// slice points into `out`, which the caller owns.
///
/// Public because the per-user dictionary lives next to the log file, and the
/// two must agree on where "per-user" is.
pub fn localDir(out: []u8) ?[]const u8 {
    var name: [32]u16 = undefined;
    const n_name = win32.toUtf16(&name, "LOCALAPPDATA");
    name[n_name] = 0;

    var w: [1024]u16 = undefined;
    const n = win32.GetEnvironmentVariableW(name[0..n_name :0].ptr, &w, w.len);
    if (n == 0 or n >= w.len) return null;

    const tail = "\\MarinIME";
    const len = std.unicode.utf16LeToUtf8(out[0 .. n + tail.len], w[0..n]) catch return null;
    const rest = std.fmt.bufPrint(out[len..], "{s}", .{tail}) catch return null;
    return out[0 .. len + rest.len];
}

fn init() void {
    checked = true;

    // Where is this DLL? Both the legacy marker and the fallback log
    // directory are derived from it.
    var dll_dir_buf: [1024]u8 = undefined;
    var dll_dir: []const u8 = dll_dir_buf[0..0];
    const dll = win32.modulePathOf(@ptrCast(&init));
    if (dll.len > 0) {
        const d = win32.dirOf(dll);
        if (d.len > 0 and d.len <= dll_dir_buf.len) {
            @memcpy(dll_dir_buf[0..d.len], d);
            dll_dir = dll_dir_buf[0..d.len];
        }
    }

    // Resolve the log directory. %LOCALAPPDATA%\MarinIME is writable by the
    // user the host application runs as; the DLL directory is only readable
    // once installed under C:\Program Files.
    var log_dir_buf: [1024]u8 = undefined;
    var log_dir: []const u8 = log_dir_buf[0..0];
    if (localDir(&log_dir_buf)) |ld| {
        log_dir = ld;
        // Create it once; harmless when it already exists.
        var wdir: [1024]u16 = undefined;
        const d = toWide(&wdir, log_dir);
        if (d.len > 0) _ = win32.CreateDirectoryW(d.ptr, null);
    } else if (dll_dir.len > 0) {
        @memcpy(log_dir_buf[0..dll_dir.len], dll_dir);
        log_dir = log_dir_buf[0..dll_dir.len];
    }
    if (log_dir.len == 0) return;

    // Log file path: <log dir>\marin_debug.log
    const rel = "\\marin_debug.log";
    const p = std.fmt.bufPrint(log_path_utf8[0..], "{s}{s}", .{ log_dir, rel }) catch return;
    log_path_len = p.len;

    // Resolve the %TEMP% fallback: <temp>\MarinIME\marin_debug.log. Only the
    // path is resolved here; the directory is created lazily on the first
    // failed primary write, so a read-only %TEMP% never breaks startup.
    var tmp_w: [1024]u16 = undefined;
    const tn = win32.GetTempPathW(tmp_w.len, &tmp_w);
    if (tn > 0 and tn < tmp_w.len) {
        var tmp_utf8: [1024]u8 = undefined;
        const tlen = std.unicode.utf16LeToUtf8(tmp_utf8[0..], tmp_w[0..tn]) catch 0;
        if (tlen > 0) {
            // GetTempPathW returns the path WITH a trailing backslash; strip it
            // so the "{s}\MarinIME\marin_debug.log" below does not produce a
            // double separator ("Temp\\MarinIME"), which CreateFileW rejects
            // with ERROR_PATH_NOT_FOUND.
            var t = tmp_utf8[0..tlen];
            if (t.len > 0 and t[t.len - 1] == '\\') t = t[0 .. t.len - 1];
            const tp = std.fmt.bufPrint(temp_path_utf8[0..], "{s}\\MarinIME\\marin_debug.log", .{t}) catch null;
            if (tp) |path| temp_path_len = path.len;
        }
    }

    // Logging is on when either marker exists.
    if (dll_dir.len > 0) {
        var marker: [1024]u8 = undefined;
        const m = std.fmt.bufPrint(&marker, "{s}\\marin_debug.on", .{dll_dir}) catch return;
        if (fileExists(m)) {
            active = true;
            return;
        }
    }
    var local_marker: [1024]u8 = undefined;
    const lm = std.fmt.bufPrint(&local_marker, "{s}\\marin_debug.on", .{log_dir}) catch return;
    active = fileExists(lm);
}

pub fn isEnabled() bool {
    if (!checked) init();
    return active;
}

/// Append one line to `path`. Returns false when the file cannot be opened or
/// the write is short, so the caller can try the fallback location.
fn appendFile(utf8_path: []const u8, text: []const u8) bool {
    var wide_buf: [1024]u16 = undefined;
    const w = toWide(&wide_buf, utf8_path);
    if (w.len == 0) return false;

    const h = win32.CreateFileW(
        w.ptr,
        win32.FILE_APPEND_DATA,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.OPEN_ALWAYS,
        0,
        null,
    );
    if (h == null or h.? == win32.INVALID_HANDLE_VALUE) return false;
    defer _ = win32.CloseHandle(h.?);

    var written: u32 = 0;
    _ = win32.WriteFile(h.?, text.ptr, @intCast(text.len), &written, null);
    return written == @as(u32, @intCast(text.len));
}

/// Append one line. Cheap no-op unless a marker file exists.
pub fn write(comptime fmt: []const u8, args: anytype) void {
    if (!isEnabled()) return;

    const body = std.fmt.bufPrint(&line_buf, fmt, args) catch return;

    var full: [600]u8 = undefined;
    const text = std.fmt.bufPrint(&full, "[{d}:{d}] {s}\r\n", .{
        win32.GetCurrentProcessId(),
        win32.GetTickCount(),
        body,
    }) catch return;

    if (log_path_len > 0 and appendFile(log_path_utf8[0..log_path_len], text)) return;

    // Primary location unwritable (typical: a Chromium renderer process with
    // no LOCALAPPDATA, falling back to the read-only DLL directory under
    // C:\Program Files). Retry in %TEMP%, which GetTempPathW resolves without
    // the environment block. Create the directory once, on first need.
    if (temp_path_len > 0) {
        var dir_buf: [1024]u16 = undefined;
        const tmp_dir = temp_path_utf8[0 .. temp_path_len - "\\marin_debug.log".len];
        const d = toWide(&dir_buf, tmp_dir);
        if (d.len > 0) _ = win32.CreateDirectoryW(d.ptr, null);
        _ = appendFile(temp_path_utf8[0..temp_path_len], text);
    }
}
