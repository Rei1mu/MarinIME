//! User settings shared by the TSF adapter and the settings app.
//!
//! One plain-text file, `%LOCALAPPDATA%\MarinIME\settings.txt`, so it can be
//! hand-edited as well as changed from the GUI:
//!
//!     translate=1        # 候选右侧显示英/日释义
//!     first=en           # 释义语言顺序：en（英前日后）或 ja（日前英后）
//!
//! The order decides two things at once, on purpose: which gloss the window
//! prints first, and which modifier picks it — `first=en` means Ctrl+digit
//! commits the English gloss and Alt+digit the Japanese one; `first=ja` swaps
//! both. One setting, one mental model.
//!
//! Read by the DLL inside the host process, so `cached()` keeps the parsed
//! value and only re-reads the file when it changes on disk (checked with a
//! 500 ms tick). A keystroke must never block on the file system.

const std = @import("std");
const log = @import("log.zig");
const win32 = @import("win32.zig");

pub const first_en: u8 = 0;
pub const first_ja: u8 = 1;

/// Length of the font file name field, terminator included.
pub const max_font = 64;

pub const Settings = struct {
    /// Draw the English/Japanese gloss to the right of each candidate.
    translate: bool = true,
    /// Which gloss leads: `first_en` or `first_ja`.
    first: u8 = first_en,
    /// Font file name (inside `%WINDIR%\Fonts`) that the settings window draws
    /// with. Empty means "pick a Chinese face automatically". Only the settings
    /// GUI reads this — the candidate window keeps using GDI's own font.
    font: [max_font]u8 = @splat(0),

    /// The font file name as a slice, or "" when unset.
    pub fn fontName(self: *const Settings) []const u8 {
        return std.mem.sliceTo(&self.font, 0);
    }

    /// The gloss that Ctrl+digit commits, given this order.
    pub fn primary(self: Settings) u8 {
        return self.first;
    }
    /// The gloss that Alt+digit commits — always the other one.
    pub fn secondary(self: Settings) u8 {
        return if (self.first == first_ja) first_en else first_ja;
    }
};

pub const file_name = "settings.txt";
const header =
    "# MarinIME settings\r\n" ++
    "# translate=1  候选右侧显示英/日释义（0 关闭）\r\n" ++
    "# first=en     释义顺序：en = 英前日后，ja = 日前英后\r\n" ++
    "# font=        设置窗口使用的字体文件（%WINDIR%\\Fonts 下的文件名，空 = 自动）\r\n";

/// Parse the file's text. Unknown keys are ignored, so a newer settings app
/// writing extra keys cannot break an older DLL.
pub fn parse(text: []const u8) Settings {
    var s = Settings{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "translate")) {
            s.translate = !(val.len > 0 and (val[0] == '0' or val[0] == 'f' or val[0] == 'F'));
        } else if (std.mem.eql(u8, key, "first")) {
            s.first = if (val.len >= 2 and (val[0] == 'j' or val[0] == 'J')) first_ja else first_en;
        } else if (std.mem.eql(u8, key, "font")) {
            @memset(&s.font, 0);
            const n = @min(val.len, s.font.len - 1);
            @memcpy(s.font[0..n], val[0..n]);
        }
    }
    return s;
}

/// Serialise back to file text. The caller owns `out`.
pub fn format(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: Settings) void {
    out.appendSlice(allocator, header) catch return;
    var line: [64]u8 = undefined;
    const t = std.fmt.bufPrint(&line, "translate={d}\r\n", .{@intFromBool(s.translate)}) catch return;
    out.appendSlice(allocator, t) catch return;
    const f = std.fmt.bufPrint(&line, "first={s}\r\n", .{if (s.first == first_ja) "ja" else "en"}) catch return;
    out.appendSlice(allocator, f) catch return;
    out.appendSlice(allocator, "font=") catch return;
    out.appendSlice(allocator, s.fontName()) catch return;
    out.appendSlice(allocator, "\r\n") catch return;
}

// ---------------------------------------------------------------------------
// File access
// ---------------------------------------------------------------------------

fn toWide(buf: []u16, s: []const u8) [:0]const u16 {
    const n = win32.toUtf16(buf[0 .. buf.len - 1], s);
    buf[n] = 0;
    return buf[0..n :0];
}

fn filePath(out: []u8) ?[]const u8 {
    var dir_buf: [1024]u8 = undefined;
    const dir = log.localDir(&dir_buf) orelse return null;
    var wdir: [1024]u16 = undefined;
    const w = toWide(&wdir, dir);
    if (w.len > 0) _ = win32.CreateDirectoryW(w.ptr, null);
    return std.fmt.bufPrint(out, "{s}\\{s}", .{ dir, file_name }) catch null;
}

/// Read the file into `buf` and parse it. Returns defaults when the file is
/// missing, which is the first-run case and must not be an error.
pub fn loadInto(buf: []u8) Settings {
    var path_buf: [1024]u8 = undefined;
    const path = filePath(&path_buf) orelse return .{};
    var wide: [1024]u16 = undefined;
    const w = toWide(&wide, path);

    const h = win32.CreateFileW(
        w.ptr,
        win32.GENERIC_READ,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.OPEN_EXISTING,
        0,
        null,
    ) orelse return .{};
    if (h == win32.INVALID_HANDLE_VALUE) return .{};
    defer _ = win32.CloseHandle(h);

    const size = win32.GetFileSize(h, null);
    if (size == 0 or size == 0xFFFF_FFFF) return .{};
    const n: u32 = @min(size, @as(u32, @intCast(buf.len)));
    var read: u32 = 0;
    if (win32.ReadFile(h, buf.ptr, n, &read, null) == 0 or read == 0) return .{};
    return parse(buf[0..read]);
}

pub fn load(allocator: std.mem.Allocator) Settings {
    _ = allocator;
    var buf: [4096]u8 = undefined;
    return loadInto(&buf);
}

/// Write the settings file. Returns false when it cannot be written (the
/// caller still applies them in memory).
pub fn save(allocator: std.mem.Allocator, s: Settings) bool {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    format(&out, allocator, s);

    var path_buf: [1024]u8 = undefined;
    const path = filePath(&path_buf) orelse return false;
    var wide: [1024]u16 = undefined;
    const w = toWide(&wide, path);

    const h = win32.CreateFileW(
        w.ptr,
        win32.GENERIC_WRITE,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.CREATE_ALWAYS,
        0,
        null,
    ) orelse return false;
    if (h == win32.INVALID_HANDLE_VALUE) return false;
    defer _ = win32.CloseHandle(h);

    var written: u32 = 0;
    _ = win32.WriteFile(h, out.items.ptr, @intCast(out.items.len), &written, null);
    return written == @as(u32, @intCast(out.items.len));
}

// ---------------------------------------------------------------------------
// Cached access for the hot path
// ---------------------------------------------------------------------------

var cache_value: Settings = .{};
var cache_tick: u32 = 0;
var cache_valid: bool = false;

/// The settings, re-read from disk at most twice a second. Called once per
/// conversion (and once per keystroke for the key mapping), so the file is
/// touched a couple of times a second at most while typing.
pub fn cached() Settings {
    const now = win32.GetTickCount();
    if (cache_valid and now -% cache_tick < 500) return cache_value;
    cache_tick = now;
    cache_valid = true;
    var buf: [4096]u8 = undefined;
    cache_value = loadInto(&buf);
    return cache_value;
}

/// Drop the cache so the next `cached()` sees a change immediately. The
/// settings app cannot reach into the DLL, but the GUI saves and the DLL
/// picks it up within half a second anyway.
pub fn invalidate() void {
    cache_valid = false;
}

// ---------------------------------------------------------------------------
// Tests (pure parsing)
// ---------------------------------------------------------------------------

test "parse reads both keys" {
    const s = parse("translate=0\r\nfirst=ja\r\n");
    try std.testing.expect(!s.translate);
    try std.testing.expectEqual(first_ja, s.first);
    try std.testing.expectEqual(first_ja, s.primary());
    try std.testing.expectEqual(first_en, s.secondary());
}

test "parse defaults and tolerates junk" {
    const d = parse("");
    try std.testing.expect(d.translate);
    try std.testing.expectEqual(first_en, d.first);
    try std.testing.expectEqual(first_ja, d.secondary());
    // Comments, blanks, unknown keys and stray spacing are all fine.
    const s = parse("# x\r\n\r\nunknown=1\r\n  translate = 1  \r\nfirst = en\r\n");
    try std.testing.expect(s.translate);
    try std.testing.expectEqual(first_en, s.first);
}

test "format round-trips through parse" {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);
    format(&out, std.testing.allocator, .{ .translate = false, .first = first_ja });
    const back = parse(out.items);
    try std.testing.expect(!back.translate);
    try std.testing.expectEqual(first_ja, back.first);
}
