//! Per-user dictionary and usage frequency, persisted under
//! `%LOCALAPPDATA%\MarinIME\`.
//!
//! Two files, both plain text and both safe to edit by hand while the engine
//! is stopped:
//!
//!   * `user_zh.txt` — the Chinese user dictionary, one entry per line:
//!         pinyin=text=commit-count
//!     `#` starts a comment. The engine loads it at start-up and rewrites it
//!     whenever the user commits a candidate, so the ranking learned from the
//!     user's own typing survives a restart.
//!   * `user_en.json` — the English converter's selection counts
//!     (`{"hello":3,"world":1}`), serialized by `english.zig`.
//!
//! Why raw Win32 and not `std.fs`: the engine links no libc, and this module
//! runs in the same process as the tray icon and the pipe server — keeping it
//! to CreateFileW/ReadFile/WriteFile means no runtime dependency at all.
//!
//! Every function here is best-effort: a missing, unreadable or unwritable
//! file must never stop the engine from starting or from converting.

const std = @import("std");
const conv = @import("converter.zig");
const chinese = @import("language/chinese.zig");
const english = @import("language/english.zig");
const log = @import("log.zig");
const win32 = @import("win32.zig");

const zh_file = "user_zh.txt";
const en_file = "user_en.json";

/// Written once at the top of `user_zh.txt` so a hand-edited file is obvious.
const zh_header = "# MarinIME user dictionary: pinyin=text=commit-count\r\n";

/// One parsed line of `user_zh.txt`.
pub const ZhEntry = struct {
    pinyin: []const u8,
    text: []const u8,
    count: u32,
};

/// Parse one `pinyin=text=count` line. Returns null for blanks, comments and
/// anything malformed — a bad line is skipped, not fatal.
pub fn parseZhLine(line: []const u8) ?ZhEntry {
    var l = line;
    while (l.len > 0 and (l[l.len - 1] == '\r' or l[l.len - 1] == ' ' or l[l.len - 1] == '\t')) {
        l = l[0 .. l.len - 1];
    }
    if (l.len == 0 or l[0] == '#') return null;

    var it = std.mem.splitScalar(u8, l, '=');
    const pinyin = it.next() orelse return null;
    const text = it.next() orelse return null;
    const count_str = it.next() orelse "1";
    if (pinyin.len == 0 or text.len == 0) return null;
    const count = std.fmt.parseInt(u32, count_str, 10) catch 1;
    if (count == 0) return null;
    return .{ .pinyin = pinyin, .text = text, .count = count };
}

/// Format one entry back into a file line. The buffer must be at least
/// `pinyin.len + text.len + 24` bytes.
pub fn formatZhLine(buf: []u8, pinyin: []const u8, text: []const u8, count: u32) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}={s}={d}\r\n", .{ pinyin, text, count }) catch null;
}

/// Load every user-data file into the converters. `zh` and `en` are the
/// engine's Chinese and English converters; either may be null.
pub fn loadAll(allocator: std.mem.Allocator, zh: ?*conv.Converter, en: ?*conv.Converter) void {
    if (zh) |c| {
        if (readFile(allocator, zh_file)) |text| {
            defer allocator.free(text);
            var loaded: usize = 0;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (parseZhLine(line)) |e| {
                    chinese.setUserWord(c, e.pinyin, e.text, e.count);
                    loaded += 1;
                }
            }
            log.write("userdata: loaded {d} user words", .{loaded});
        }
    }
    if (en) |c| {
        if (readFile(allocator, en_file)) |text| {
            defer allocator.free(text);
            english.deserializeLearned(c, text) catch {
                log.write("userdata: user_en.json unreadable, starting fresh", .{});
            };
        }
    }
}

/// Rewrite both files from the converters' current state.
pub fn save(allocator: std.mem.Allocator, zh: ?*conv.Converter, en: ?*conv.Converter) void {
    if (zh) |c| saveZh(allocator, c);
    if (en) |c| saveEn(allocator, c);
}

fn saveZh(allocator: std.mem.Allocator, c: *conv.Converter) void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    buf.appendSlice(allocator, zh_header) catch return;
    for (chinese.userWords(c)) |w| {
        var line: [chinese_max_line]u8 = undefined;
        const formatted = formatZhLine(&line, w.pinyin, w.text, w.count) orelse continue;
        buf.appendSlice(allocator, formatted) catch return;
    }
    if (!writeFile(zh_file, buf.items)) {
        log.write("userdata: could not write {s}", .{zh_file});
    }
}

fn saveEn(allocator: std.mem.Allocator, c: *conv.Converter) void {
    const json = english.serializeLearned(c, allocator) catch return;
    defer allocator.free(json);
    if (!writeFile(en_file, json)) {
        log.write("userdata: could not write {s}", .{en_file});
    }
}

/// Enough for a 96-byte pinyin, a 64-byte text, the separators and the count.
const chinese_max_line: usize = 96 + 64 + 24;

/// `<data dir>\<name>` into `out`, or null when the directory cannot be
/// resolved. The directory is created on demand: a first run has no
/// `%LOCALAPPDATA%\MarinIME` yet.
fn dataFilePath(out: []u8, name: []const u8) ?[]const u8 {
    var dir_buf: [1024]u8 = undefined;
    const dir = log.localDir(&dir_buf) orelse return null;
    var wdir: [1024]u16 = undefined;
    const w = toWide(&wdir, dir);
    if (w.len > 0) _ = win32.CreateDirectoryW(w.ptr, null);
    return std.fmt.bufPrint(out, "{s}\\{s}", .{ dir, name }) catch null;
}

fn toWide(buf: []u16, s: []const u8) [:0]const u16 {
    const n = win32.toUtf16(buf[0 .. buf.len - 1], s);
    buf[n] = 0;
    return buf[0..n :0];
}

/// Whole file as an owned buffer, or null when it does not exist / cannot be
/// read. The caller frees.
fn readFile(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    var path_buf: [1024]u8 = undefined;
    const path = dataFilePath(&path_buf, name) orelse return null;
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
    ) orelse return null;
    if (h == win32.INVALID_HANDLE_VALUE) return null;
    defer _ = win32.CloseHandle(h);

    const size = win32.GetFileSize(h, null);
    // 0xFFFFFFFF is INVALID_FILE_SIZE, i.e. the query failed; a zero-byte
    // file is a valid (if pointless) empty dictionary.
    if (size == 0 or size == 0xFFFF_FFFF) return null;

    const buf = allocator.alloc(u8, size) catch return null;
    var read: u32 = 0;
    if (win32.ReadFile(h, buf.ptr, size, &read, null) == 0 or read != size) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

/// Replace the file's contents. Returns false when it cannot be written —
/// the caller logs and carries on without persistence.
fn writeFile(name: []const u8, bytes: []const u8) bool {
    var path_buf: [1024]u8 = undefined;
    const path = dataFilePath(&path_buf, name) orelse return false;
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
    _ = win32.WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null);
    return written == @as(u32, @intCast(bytes.len));
}

// ---------------------------------------------------------------------------
// Tests (pure parsing/formatting — no file system, no Win32)
// ---------------------------------------------------------------------------

test "parseZhLine reads pinyin=text=count" {
    const e = parseZhLine("nihao=\u{4f60}\u{597d}\u{554a}=3").?;
    try std.testing.expectEqualStrings("nihao", e.pinyin);
    try std.testing.expectEqualStrings("\u{4f60}\u{597d}\u{554a}", e.text);
    try std.testing.expectEqual(@as(u32, 3), e.count);
}

test "parseZhLine tolerates CRLF, comments and missing counts" {
    const e = parseZhLine("ni=\u{4f60}\r").?;
    try std.testing.expectEqual(@as(u32, 1), e.count);
    try std.testing.expect(parseZhLine("# a comment") == null);
    try std.testing.expect(parseZhLine("") == null);
    try std.testing.expect(parseZhLine("   ") == null);
    try std.testing.expect(parseZhLine("nope") == null); // no text
    try std.testing.expect(parseZhLine("=x") == null); // no pinyin
    try std.testing.expect(parseZhLine("ni=\u{4f60}=abc") == null); // bad count
    try std.testing.expect(parseZhLine("ni=\u{4f60}=0") == null); // zero count
}

test "formatZhLine round-trips through parseZhLine" {
    var buf: [chinese_max_line]u8 = undefined;
    const line = formatZhLine(&buf, "wohenxihuan", "\u{6211}\u{5f88}\u{559c}\u{6b22}", 7).?;
    const back = parseZhLine(line).?;
    try std.testing.expectEqualStrings("wohenxihuan", back.pinyin);
    try std.testing.expectEqualStrings("\u{6211}\u{5f88}\u{559c}\u{6b22}", back.text);
    try std.testing.expectEqual(@as(u32, 7), back.count);
}
