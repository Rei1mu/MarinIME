//! System font list for the settings window.
//!
//! dvui's built-in fallback face is Bitstream Vera, which has no CJK glyphs —
//! that is why every Chinese character in the settings dialog used to render as
//! an empty box. The fix is to hand dvui a system font that does have them, and
//! let the user pick which one.
//!
//! The list comes from
//! `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts`, where each value
//! is `<display name> = <file name>`. Enumerating the registry instead of
//! globbing `C:\Windows\Fonts` is deliberate: the registry supplies the display
//! name, so the dropdown can say "微软雅黑" instead of "msyh.ttc".

const std = @import("std");
const win32 = @import("win32.zig");

/// A machine with more than 512 installed faces is not a case worth handling;
/// the dialog would be unusable long before that.
pub const max_fonts = 512;
pub const max_name = 96;
pub const max_file = 64;

/// The family name dvui is told about. Not the real font name: dvui looks fonts
/// up by the key it was registered under, so one stable key lets the user swap
/// the underlying file without touching the theme.
pub const family = "MarinUI";

pub const Entry = struct {
    /// Display name, UTF-8, zero-padded.
    name: [max_name]u8 = @splat(0),
    /// File name inside `%WINDIR%\Fonts`, UTF-8, zero-padded.
    file: [max_file]u8 = @splat(0),

    pub fn nameSlice(self: *const Entry) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }

    pub fn fileSlice(self: *const Entry) []const u8 {
        return std.mem.sliceTo(&self.file, 0);
    }
};

pub const List = struct {
    items: [max_fonts]Entry = undefined,
    len: usize = 0,

    pub fn slice(self: *const List) []const Entry {
        return self.items[0..self.len];
    }

    pub fn indexOfFile(self: *const List, file: []const u8) ?usize {
        for (self.slice(), 0..) |*e, i| {
            if (std.ascii.eqlIgnoreCase(e.fileSlice(), file)) return i;
        }
        return null;
    }
};

const fonts_key = win32.L("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts");

/// Fill `out` with the installed TrueType/OpenType faces, sorted by display
/// name. Silently returns an empty list when the registry key cannot be read;
/// the caller falls back to dvui's built-in font, which still works for ASCII.
pub fn enumerate(out: *List) void {
    out.len = 0;

    var hkey: win32.HKEY = undefined;
    if (win32.RegOpenKeyExW(win32.HKEY_LOCAL_MACHINE, fonts_key, 0, win32.KEY_READ, &hkey) != win32.ERROR_SUCCESS)
        return;
    defer _ = win32.RegCloseKey(hkey);

    var index: u32 = 0;
    while (out.len < max_fonts) : (index += 1) {
        var name16: [256]u16 = undefined;
        var name_chars: u32 = name16.len;
        // Declared as UTF-16 so the buffer is 2-byte aligned; the API still
        // wants a byte count, hence the cast and the doubling.
        var data16: [256]u16 = undefined;
        var data_bytes: u32 = data16.len * 2;
        var kind: u32 = 0;

        const rc = win32.RegEnumValueW(
            hkey,
            index,
            &name16,
            &name_chars,
            null,
            &kind,
            @ptrCast(&data16),
            &data_bytes,
        );
        if (rc == win32.ERROR_NO_MORE_ITEMS) break;
        if (rc != win32.ERROR_SUCCESS) break;
        if (kind != win32.REG_SZ) continue;
        if (name_chars == 0 or data_bytes < 4) continue;

        // The value data is a UTF-16 file name, terminator included.
        const file16 = data16[0 .. data_bytes / 2];
        var file_utf8: [max_file]u8 = @splat(0);
        const file_len = std.unicode.utf16LeToUtf8(file_utf8[0 .. file_utf8.len - 1], trimNul16(file16)) catch continue;

        if (!isFontFile(file_utf8[0..file_len])) continue;

        var name_utf8: [max_name]u8 = @splat(0);
        const name_len = std.unicode.utf16LeToUtf8(
            name_utf8[0 .. name_utf8.len - 1],
            trimNul16(name16[0..name_chars]),
        ) catch continue;
        const display = stripTypeSuffix(name_utf8[0..name_len]);
        if (display.len == 0) continue;
        // Vertical-writing variants share the file with the upright face and
        // only differ by a leading '@'; listing both would be noise.
        if (display[0] == '@') continue;

        // A .ttc collection yields one registry value per face, sometimes under
        // different names but always with the same file. Keep the first.
        if (out.indexOfFile(file_utf8[0..file_len]) != null) continue;

        var e = &out.items[out.len];
        e.* = .{};
        @memcpy(e.name[0..display.len], display);
        @memcpy(e.file[0..file_len], file_utf8[0..file_len]);
        out.len += 1;
    }

    sortByName(out.items[0..out.len]);
}

fn trimNul16(s: []const u16) []const u16 {
    const end = std.mem.indexOfScalar(u16, s, 0) orelse s.len;
    return s[0..end];
}

/// `"SimHei (TrueType)"` → `"SimHei"`. The suffix carries no information the
/// user wants in a dropdown.
fn stripTypeSuffix(name: []const u8) []const u8 {
    const suffixes = [_][]const u8{ " (TrueType)", " (OpenType)", " (All Res)", " (VGA res)" };
    for (suffixes) |s| {
        if (std.mem.endsWith(u8, name, s)) return name[0 .. name.len - s.len];
    }
    return name;
}

fn isFontFile(file: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(file, ".ttf") or
        std.ascii.endsWithIgnoreCase(file, ".ttc") or
        std.ascii.endsWithIgnoreCase(file, ".otf");
}

/// Insertion sort. The list is a few hundred entries and this runs once at
/// start-up, so the quadratic factor does not matter.
fn sortByName(items: []Entry) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        var j = i;
        while (j > 0 and std.mem.order(u8, items[j - 1].nameSlice(), items[j].nameSlice()) == .gt) : (j -= 1) {
            const tmp = items[j - 1];
            items[j - 1] = items[j];
            items[j] = tmp;
        }
    }
}

// ---------------------------------------------------------------------------
// Reading a face off disk
// ---------------------------------------------------------------------------

/// Read `%WINDIR%\Fonts\<file>` into memory. The caller owns the result.
/// Returns null for a missing file, an unreadable one, or a size over 96 MB
/// (a font that large is not a font).
pub fn readFile(allocator: std.mem.Allocator, file: []const u8) ?[]u8 {
    var path_buf: [1024]u8 = undefined;
    const dir = windowsDir() orelse return null;
    const path = std.fmt.bufPrint(&path_buf, "{s}\\Fonts\\{s}", .{ dir, file }) catch return null;

    var wide: [1024]u16 = undefined;
    const n = win32.toUtf16(wide[0 .. wide.len - 1], path);
    if (n == 0) return null;
    wide[n] = 0;

    const h = win32.CreateFileW(
        wide[0..n :0].ptr,
        win32.GENERIC_READ,
        win32.FILE_SHARE_READ,
        null,
        win32.OPEN_EXISTING,
        0,
        null,
    ) orelse return null;
    if (h == win32.INVALID_HANDLE_VALUE) return null;
    defer _ = win32.CloseHandle(h);

    const size = win32.GetFileSize(h, null);
    if (size == 0 or size == 0xFFFF_FFFF or size > 96 * 1024 * 1024) return null;

    const bytes = allocator.alloc(u8, size) catch return null;
    var read: u32 = 0;
    if (win32.ReadFile(h, bytes.ptr, size, &read, null) == 0 or read != size) {
        allocator.free(bytes);
        return null;
    }
    return bytes;
}

var g_dir: [260]u8 = undefined;
var g_dir_len: usize = 0;
var g_dir_ready: bool = false;

fn windowsDir() ?[]const u8 {
    if (g_dir_ready) return if (g_dir_len > 0) g_dir[0..g_dir_len] else null;
    g_dir_ready = true;

    var wide: [260]u16 = undefined;
    const n = win32.GetWindowsDirectoryW(&wide, wide.len);
    if (n == 0 or n >= wide.len) return null;
    g_dir_len = std.unicode.utf16LeToUtf8(&g_dir, wide[0..n]) catch 0;
    return if (g_dir_len > 0) g_dir[0..g_dir_len] else null;
}

/// Pick a face that is guaranteed to cover Chinese. `wanted` wins when it is
/// installed; otherwise the list is walked in order of "most likely present on
/// a Simplified Chinese Windows".
pub fn resolve(list: *const List, wanted: []const u8) ?usize {
    if (wanted.len > 0) {
        if (list.indexOfFile(wanted)) |i| return i;
    }
    const order = [_][]const u8{
        "simhei.ttf", // 黑体 — the default this dialog asks for
        "msyh.ttc", // 微软雅黑
        "simkai.ttf", // 楷体
        "simfang.ttf", // 仿宋
        "msyh.ttf", // 雅黑 (pre-Win8 name)
        "simsun.ttc", // 宋体
        "Deng.ttf", // 等线
        "simli.ttf", // 隶书
        "SIMYOU.TTF", // 幼圆
    };
    for (order) |f| {
        if (list.indexOfFile(f)) |i| return i;
    }
    return if (list.len > 0) 0 else null;
}
