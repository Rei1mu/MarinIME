//! `marin_engine.exe` — the x64 conversion service.
//!
//! This process owns everything expensive: the three dictionaries and their
//! converters. The TSF adapter (`marin_tsf.dll`) owns everything that must
//! live in the host application: the composition, the reading buffer, the
//! candidate window. They talk over one message-mode named pipe.
//!
//! Why a separate process at all: a keyboard TIP is an in-proc COM server, so
//! a 64-bit DLL is never loaded into a 32-bit host. Putting the language stack
//! here means the DLL has no language data at all and can be compiled for
//! either bitness with no source changes — the 32-bit build is the same file,
//! just a different target.
//!
//! Shape of the process:
//!
//!   * singleton — the first pipe instance carries
//!     `FILE_FLAG_FIRST_PIPE_INSTANCE`, so a second engine fails to start
//!     instead of competing for clients;
//!   * one thread per connected client, so two apps typing at once never wait
//!     on each other;
//!   * one mutex around the converters, because they are not thread-safe (the
//!     Chinese converter resets an arena on every call);
//!   * exits on its own after a minute with no clients, so it cannot linger
//!     after the IME is unregistered.

const std = @import("std");
const conv = @import("converter.zig");
const chinese = @import("language/chinese.zig");
const english = @import("language/english.zig");
const japanese = @import("language/japanese.zig");
const translate = @import("language/translate.zig");
const log = @import("log.zig");
const proto = @import("protocol.zig");
const pipe = @import("pipe.zig");
const userdata = @import("userdata.zig");
const win32 = @import("win32.zig");

// ---------------------------------------------------------------------------
// Process-wide state
// ---------------------------------------------------------------------------

var g_debug_alloc: std.heap.DebugAllocator(.{}) = .init;
var g_alloc: std.mem.Allocator = undefined;

/// Serialises every converter call. `english.learn` mutates a hash map and
/// `chinese.convert` resets a shared arena, so concurrent use would corrupt
/// both.
var g_lock: std.atomic.Mutex = .unlocked;

/// Spin, then yield, so a contended lock never pins a core for long.
/// The critical section is a single convert call (microseconds), so this is
/// cheaper than pulling in `std.Io.Mutex`, which needs an `Io` instance.
fn lockConverters() void {
    var spins: u32 = 0;
    while (!g_lock.tryLock()) {
        if (spins < 64) {
            spins += 1;
            std.atomic.spinLoopHint();
        } else {
            std.Thread.yield() catch {};
        }
    }
}

var g_zh: ?*conv.Converter = null;
var g_en: ?*conv.Converter = null;
var g_ja: ?*conv.Converter = null;

/// Built-in 中→英/日 gloss table. Loaded once at start-up from the embedded
/// `dict/translate.txt`; a lookup miss just means the candidate shows no
/// translation.
var g_gloss: ?translate.Table = null;

/// Scratch for a typo-corrected reading. Module-level because `dispatch` runs
/// under `g_lock`, and because the corrected slice has to outlive the block
/// that produced it (the reply's display field copies from it later).
var g_fixed_buf: [proto.max_reading]u8 = undefined;

var g_clients: std.atomic.Value(u32) = .init(0);

/// The 中/英 state the tray icon shows. Every adapter reports it on
/// activation, on focus and on a Shift tap, so this tracks the focused window.
var g_mode: std.atomic.Value(bool) = .init(false);
/// Advances on every change of `g_mode`.
var g_mode_seq: std.atomic.Value(u32) = .init(0);
/// Advances only when the *user* clicks the tray icon. That is the one change
/// every window follows within a poll interval; a Shift tap in one window
/// moves the icon without dragging the others along.
var g_click_seq: std.atomic.Value(u32) = .init(0);

/// 全角 / 半角 input state. Default 半角 (half width), the classic IME
/// default. Only the tray menu changes it — see `trayMenuChoice`.
var g_width_full: std.atomic.Value(bool) = .init(false);
/// 简中 / 繁体 input state. Default 简体 (zh-cn).
var g_trad_tw: std.atomic.Value(bool) = .init(false);

/// How long the engine idles with zero clients before exiting.
const idle_timeout_secs: u32 = 60;
const watchdog_tick_secs: u32 = 5;

/// Whether this process runs elevated, decided once in `main`. The engine's
/// manifest asks for `requireAdministrator`, so it normally is — and that
/// changes how the idle watchdog below behaves.
var g_elevated: bool = false;

fn converterFor(lang: u32) ?*conv.Converter {
    return switch (lang) {
        @intFromEnum(proto.Lang.en) => g_en,
        @intFromEnum(proto.Lang.ja) => g_ja,
        // zh, plus anything unknown from an older peer: fall back to Chinese
        // rather than returning nothing.
        else => g_zh,
    };
}

/// Adopt a 中/英 state reported by an adapter and redraw the tray icon.
/// (`is_english`, not `english`: that name is the English-language module.)
fn setMode(is_english: bool) void {
    if (g_mode.load(.monotonic) == is_english) return;
    g_mode.store(is_english, .monotonic);
    _ = g_mode_seq.fetchAdd(1, .monotonic);
    trayUpdate();
}

/// The tray icon was clicked: flip the mode and mark it as a user override.
fn trayClick() void {
    const next = !g_mode.load(.monotonic);
    g_mode.store(next, .monotonic);
    _ = g_mode_seq.fetchAdd(1, .monotonic);
    _ = g_click_seq.fetchAdd(1, .monotonic);
    trayUpdate();
    log.write("tray: click -> english={}", .{next});
}

/// Stamp the reply with the current 中/英 state, so any request doubles as a
/// mode poll and a `convert` never needs a separate round trip.
fn stampMode(rep: *proto.Reply) void {
    rep.mode = @intFromBool(g_mode.load(.monotonic));
    rep.mode_seq = g_mode_seq.load(.monotonic);
    rep.click_seq = g_click_seq.load(.monotonic);
    rep.width = @intFromBool(g_width_full.load(.monotonic));
    rep.variant = @intFromBool(g_trad_tw.load(.monotonic));
}

// ---------------------------------------------------------------------------
// Request handling
// ---------------------------------------------------------------------------

/// True when every byte is an ASCII letter — the only case where an English
/// word can possibly match the reading. The `'` syllable separator is not a
/// letter, so "xi'an" correctly offers no English candidates.
fn isAsciiLetters(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        const lower = ch | 0x20;
        if (lower < 'a' or lower > 'z') return false;
    }
    return true;
}

/// How many English word candidates are merged into a Chinese conversion.
/// Enough to cover the useful ones (hello → hello), few enough that they
/// never crowd the Chinese list out of the window.
const max_english_candidates: usize = 6;

/// Persist the user dictionary, at most this often. Committing a candidate
/// must not turn into a disk write storm when the user pages through a long
/// list, and the idle watchdog saves once more before the process exits, so
/// the throttle never loses the last commit.
const save_throttle_ms: u32 = 500;
var last_save_tick: u32 = 0;

fn saveUserData() void {
    userdata.save(g_alloc, g_zh, g_en);
}

fn saveUserDataThrottled() void {
    const now = win32.GetTickCount();
    // Wrapping subtraction: GetTickCount wraps after ~49 days.
    if (now -% last_save_tick < save_throttle_ms) return;
    last_save_tick = now;
    saveUserData();
}

/// Append up to `max_english_candidates` English word candidates to `list`.
/// A failure here is not worth failing the conversion over: the Chinese
/// candidates stand on their own.
fn mergeEnglish(allocator: std.mem.Allocator, en: *conv.Converter, reading: []const u8, list: *std.ArrayList(conv.Candidate)) !void {
    var elist = try en.convert(allocator, reading);
    defer elist.deinit(allocator);
    var added: usize = 0;
    for (elist.items) |cand| {
        if (added >= max_english_candidates) break;
        if (list.items.len >= proto.max_candidates) break;
        try list.append(allocator, cand);
        added += 1;
    }
}

/// Fill `rep` for `req`. Returns true when the connection should be closed
/// after the reply is sent.
fn dispatch(req: *const proto.Request, rep: *proto.Reply) bool {
    // A peer from a *newer* build: answer with "no candidates" rather than
    // guessing at a layout we do not know. An older peer is fine — every field
    // it can see is a prefix of the current struct (see `replySizeFor`).
    if (req.version > proto.version) {
        log.write("protocol: client v{d} is newer than engine v{d}", .{ req.version, proto.version });
        return false;
    }

    if (req.kind == @intFromEnum(proto.Kind.shutdown)) {
        // Last chance to persist: the process is about to go away.
        saveUserData();
        return true;
    }

    // 中/英 state, handled *before* the converter lock: a tray click must
    // never queue behind a convert, and answering it must not stall one.
    // `set_mode` adopts the adapter's state (the icon follows the focused
    // window); `get_mode` is read-only, which is what stops a background
    // window's 250 ms poll from fighting the window the user is typing in.
    if (req.kind == @intFromEnum(proto.Kind.set_mode)) {
        setMode(req.mode == proto.mode_english);
        stampMode(rep);
        return false;
    }
    if (req.kind == @intFromEnum(proto.Kind.get_mode)) {
        stampMode(rep);
        return false;
    }

    lockConverters();
    defer g_lock.unlock();

    if (req.kind == @intFromEnum(proto.Kind.learn)) {
        if (converterFor(req.lang)) |c| {
            const choice = req.choiceSlice();
            if (choice.len > 0) {
                // The adapter knows both halves of the commit: which pinyin
                // was typed and which candidate was chosen. That pair is the
                // user-dictionary entry.
                c.learnChoice(req.readingSlice(), choice);
            } else if (req.readingSlice().len > 0) {
                c.learn(req.readingSlice());
            }
        }
        saveUserDataThrottled();
        return false;
    }

    // Shift+digit on a user-word candidate: drop the entry the adapter named.
    // Persisted immediately — a deletion the user asked for must not be lost
    // because the engine happened to exit before the next throttled save.
    if (req.kind == @intFromEnum(proto.Kind.forget)) {
        var removed = false;
        if (req.lang == @intFromEnum(proto.Lang.zh)) {
            if (g_zh) |c| {
                removed = chinese.forgetUserWord(c, req.readingSlice(), req.choiceSlice());
                // The adapter may hold a different reading than the entry was
                // learned under (`jh` for a word taught as `jiahao`), so fall
                // back to matching the text alone.
                if (!removed) removed = chinese.forgetUserWordByText(c, req.choiceSlice());
            }
        }
        if (removed) {
            saveUserData();
            // Slot 0 is unused by a `forget` reply (count is 0), so it is the
            // natural place to answer "did anything go?".
            rep.flags2[0] |= proto.Reply.forgotten;
        }
        return false;
    }

    const c = converterFor(req.lang) orelse return false;
    const reading = req.readingSlice();
    var list = c.convert(g_alloc, reading) catch return false;
    defer list.deinit(g_alloc);

    // 中英混输: while typing Chinese, English words matching the same
    // letters are offered too ("hello" → hello). Chinese candidates keep the
    // lead, English fills the remaining slots, and English leads only when
    // the pinyin matched nothing at all.
    //
    // Done *before* 纠错 on purpose: "hello" is not spellable as pinyin, and a
    // correction pass would happily turn it into 和 + 咯 and bury the English
    // word the user obviously meant. If English matched, the reading is an
    // English word, not a typo.
    if (req.lang == @intFromEnum(proto.Lang.zh)) {
        if (g_en) |en| {
            if (isAsciiLetters(req.readingSlice())) {
                mergeEnglish(g_alloc, en, req.readingSlice(), &list) catch {};
            }
        }
    }

    // ---- 纠错 ----
    //
    // A reading that produced nothing at all is very likely a slip of the
    // fingers rather than a foreign word: `kia` for `kai`, `abn` for `ban`.
    // Try the one-edit neighbours and convert the first one that spells out.
    // Only the empty case is retried — a reading that already found
    // candidates is what the user meant, typos included.
    var corrected: ?[]const u8 = null;
    if (req.lang == @intFromEnum(proto.Lang.zh) and list.items.len == 0) {
        if (chinese.correctReading(c, reading, &g_fixed_buf)) |fixed| {
            if (c.convert(g_alloc, fixed)) |alt_result| {
                var alt = alt_result;
                if (alt.items.len > 0) {
                    list.deinit(g_alloc);
                    list = alt;
                    corrected = fixed;
                } else {
                    alt.deinit(g_alloc);
                }
            } else |_| {}
        }
    }

    // A reading whose last syllable is still being typed (`hewoz` on the way
    // to `hewozuo`). The converter answers for the readable prefix and
    // completes the missing syllable itself where it can (和我在 / 和我走);
    // the letters it could not consume travel with the reply so a commit that
    // stops short of them can put them back.
    if (req.lang == @intFromEnum(proto.Lang.zh) and corrected == null) {
        // The letters the converter left unread (`hewoz` → `z`). It decides
        // which ones, because only it knows that `nh` is 你好 rather than
        // 嗯 + half a syllable. Null covers "the whole input is the syllable"
        // (a lone `z`), where every candidate already consumes it.
        if (chinese.tailFor(c, reading)) |tail| rep.setTail(tail);
    }

    // `cand.text` points into the converter's arena, which the *next* convert
    // resets. Copy into the reply before releasing the lock.
    for (list.items, 0..) |cand, i| {
        if (i >= proto.max_candidates) break;
        rep.set(i, cand.text);
        // A candidate that completed the half-typed syllable itself already
        // contains those letters; the adapter must not add them again.
        if (cand.tail_done) rep.markTailDone(i);
        // Shift+digit may only delete what the user actually taught, so the
        // adapter has to know which rows came out of the user dictionary.
        if (cand.user_word) rep.markUserWord(i);
    }

    // Built-in 英/日 gloss for the candidates the window can show. Only the
    // first `max_translated` slots exist — a page is nine rows, so anything
    // further would never be drawn.
    if (req.lang == @intFromEnum(proto.Lang.zh)) {
        if (g_gloss) |*t| {
            for (list.items, 0..) |cand, i| {
                if (i >= proto.max_translated) break;
                if (t.lookup(cand.text)) |e| rep.setGloss(i, e.en, e.ja, e.pos);
            }
        }
    }

    if (req.lang == @intFromEnum(proto.Lang.zh)) {
        // Where the first syllable ends — what 逐音节选字 splits on. The
        // adapter has no syllable table, so this has to come from here.
        rep.setSylLen(chinese.firstSyllableLen(reading));
    }

    // The composition shows the reading split into syllables ("aw" displays
    // as "a'w"), and only the engine can compute that: the adapter holds no
    // syllable table. Chinese only — English and Japanese readings display
    // exactly as typed. Stamped even with zero candidates, so a reading the
    // converters reject still shows its split.
    if (req.lang == @intFromEnum(proto.Lang.zh)) {
        var dbuf: [proto.max_reading]u8 = undefined;
        // A corrected reading shows what the engine actually read, so the
        // user can see why `kia` produced 开.
        const shown = corrected orelse req.readingSlice();
        rep.setDisplay(chinese.displayReading(&dbuf, shown));
    }
    return false;
}

/// Serve one client until it disconnects. Runs on its own thread.
fn serve(handle: ?*anyopaque) void {
    var srv = pipe.Server{ .handle = handle };
    var greeted = false;
    defer {
        srv.disconnect();
        srv.close();
        _ = g_clients.fetchSub(1, .monotonic);
    }

    while (true) {
        var req: proto.Request = .{};
        if (!srv.readRequest(&req)) return;
        if (!greeted) {
            greeted = true;
            log.write("protocol: client v{d} -> engine v{d}, replying {d} bytes", .{ req.version, proto.version, proto.replySizeFor(req.version) });
        }
        var rep: proto.Reply = .{};
        const stop = dispatch(&req, &rep);
        // Every reply carries the tray state: the adapter reads it after a
        // convert as readily as after a get_mode.
        stampMode(&rep);
        // An adapter from an older build has a smaller `Reply`; a message-mode
        // read fails outright when the message is bigger than its buffer, so
        // it gets exactly the bytes its version knows (see `replySizeFor`).
        if (!srv.writeReplySized(&rep, proto.replySizeFor(req.version))) return;
        if (stop) return;
    }
}

// ---------------------------------------------------------------------------
// Idle watchdog
// ---------------------------------------------------------------------------

fn watchdog() void {
    var idle: u32 = 0;
    while (true) {
        win32.Sleep(watchdog_tick_secs * 1000);
        if (g_clients.load(.monotonic) == 0) {
            idle += watchdog_tick_secs;
            // No clients means nothing is in flight: every request is
            // synchronous, so a zero count really is "safe to die".
            if (idle >= idle_timeout_secs) {
                // Persist whatever the user taught us before the process
                // goes: the last commit may have been inside the save
                // throttle window.
                saveUserData();
                if (g_elevated) {
                    // An elevated engine never self-exits. Restarting it costs
                    // the user a UAC consent dialog (see spawnEngine), and the
                    // adapter cannot create it at all from a normal host
                    // process — so the cheap option is to stay resident. This
                    // is also what keeps the 中/英 tray icon in the
                    // notification area between sessions.
                    idle = 0;
                    continue;
                }
                // Delete the icon before the process goes: an icon whose
                // owner died without NIM_DELETE sits in the notification
                // area until the user hovers over it.
                trayRemove();
                win32.ExitProcess(0);
            }
        } else {
            idle = 0;
        }
    }
}

// ---------------------------------------------------------------------------
// Tray icon — the bottom-right 中/英 indicator
// ---------------------------------------------------------------------------
//
// Why it lives here and not in the adapter: the DLL is loaded into *every*
// host application (and into Explorer's TIP probe), so an icon owned by the
// DLL would appear once per process. The engine is a singleton, so this is
// the one and only MarinIME indicator in the notification area — and it lives
// exactly as long as MarinIME is switched on somewhere, because the idle
// watchdog above takes it down with the process.
//
// A CTF language-bar item cannot do this job: `TF_LBI_STYLE_SHOWNINTRAY` is
// documented as not implemented, so no language-bar item reaches the
// notification area on Windows 8 and later. The adapter still registers one
// (harmless, and visible when the classic language bar is enabled), but the
// real indicator is this icon.

const TRAY_ID: u32 = 1;
const WM_TRAY: u32 = win32.WM_APP + 1;
const TRAY_QUIT: u32 = win32.WM_APP + 2;

// Right-click menu command ids. The menu is built on demand and destroyed
// after `TrackPopupMenu` returns, so there is nothing to keep alive.
const CMD_MODE_ZH: usize = 1;
const CMD_MODE_EN: usize = 2;
const CMD_WIDTH_HALF: usize = 3;
const CMD_WIDTH_FULL: usize = 4;
const CMD_TRAD_CN: usize = 5;
const CMD_TRAD_TW: usize = 6;
const CMD_SETTINGS: usize = 7;

const tray_class: [*:0]const u16 = win32.L("MarinEngineTray");
const tray_title: [*:0]const u16 = win32.L("MarinIME");
const tray_face: [*:0]const u16 = win32.L("Microsoft YaHei");

const TIP_ZH = "MarinIME \u{4e2d}\u{6587}";
const TIP_EN = "MarinIME \u{82f1}\u{6587}";
const GLYPH_ZH = "\u{4e2d}";
const GLYPH_EN = "\u{82f1}";

var g_tray_hwnd: ?win32.HWND = null;
var g_tray_ready: std.atomic.Value(bool) = .init(false);
/// Drawn once at start-up and never freed: the icons reference their bitmaps,
/// and there are exactly two for the lifetime of the process. `HICON` is
/// already optional (`?*anyopaque`), so these hold null until drawn.
var g_tray_icon_zh: win32.HICON = null;
var g_tray_icon_en: win32.HICON = null;
/// `TaskbarCreated`, resolved once at start. Explorer restarts lose every
/// tray icon, and this broadcast is the only way to be told.
var g_taskbar_msg: u32 = 0;

/// Draw a filled tile carrying one CJK glyph and turn it into an HICON.
///
/// Two details that are easy to get wrong and invisible when wrong:
///   * GDI leaves the alpha byte of a 32bpp DIB at zero, and a renderer that
///     honours alpha would draw nothing at all — so every pixel is forced
///     opaque afterwards.
///   * The mask's *set* bits are transparent; a null-bits 1bpp bitmap comes
///     back all-zero, which is exactly "nothing transparent".
///
/// The bitmaps are deliberately never freed: the icon references them, and
/// there are exactly two icons for the lifetime of the process.
fn buildTrayIcon(glyph: []const u8, bg: u32, border: u32) ?*anyopaque {
    const metric = win32.GetSystemMetrics(win32.SM_CXSMICON);
    const size: i32 = if (metric >= 16) (if (metric > 32) 32 else metric) else 16;

    const bmi = win32.BITMAPINFO{
        .bmiHeader = .{
            .biSize = @sizeOf(win32.BITMAPINFOHEADER),
            .biWidth = size,
            .biHeight = size,
            .biPlanes = 1,
            .biBitCount = 32,
            .biCompression = win32.BI_RGB,
            .biSizeImage = 0,
            .biXPelsPerMeter = 0,
            .biYPelsPerMeter = 0,
            .biClrUsed = 0,
            .biClrImportant = 0,
        },
        .bmiColors = .{0},
    };
    var bits: ?*anyopaque = null;
    const color = win32.CreateDIBSection(null, &bmi, win32.DIB_RGB_COLORS, &bits, null, 0) orelse {
        return null;
    };
    const mask = win32.CreateBitmap(size, size, 1, 1, null) orelse {
        return null;
    };
    const dc = win32.CreateCompatibleDC(null) orelse {
        return null;
    };
    // CreateFontW reports failure as a null pointer, not as an error code.
    const font = win32.CreateFontW(-12, 0, 0, 0, win32.FW_NORMAL, 0, 0, 0, win32.DEFAULT_CHARSET, 0, 0, win32.CLEARTYPE_QUALITY, 0, tray_face);
    if (@intFromPtr(font) == 0) {
        _ = win32.DeleteDC(dc);
        return null;
    }

    const old_bm = win32.SelectObject(dc, color);
    const old_font = win32.SelectObject(dc, font);
    defer _ = win32.SelectObject(dc, old_bm);
    defer _ = win32.SelectObject(dc, old_font);
    defer _ = win32.DeleteObject(font);

    const full = win32.RECT{ .left = 0, .top = 0, .right = size, .bottom = size };
    if (win32.CreateSolidBrush(bg)) |br| {
        _ = win32.FillRect(dc, &full, br);
        _ = win32.DeleteObject(br);
    }
    if (win32.CreateSolidBrush(border)) |br| {
        _ = win32.FrameRect(dc, &full, br);
        _ = win32.DeleteObject(br);
    }

    var inner = full;
    inner.left += 1;
    inner.top += 1;
    inner.right -= 1;
    inner.bottom -= 1;
    _ = win32.SetBkMode(dc, win32.TRANSPARENT);
    _ = win32.SetTextColor(dc, 0x00FF_FFFF);
    var wide: [4]u16 = undefined;
    const n = win32.toUtf16(&wide, glyph);
    if (n != 0) {
        _ = win32.DrawTextW(dc, &wide, @intCast(n), &inner, win32.DT_CENTER | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
    }

    if (bits) |p| {
        const px: [*]u8 = @ptrCast(p);
        const stride: usize = @intCast(size * 4);
        const dim: usize = @intCast(size);
        var y: usize = 0;
        while (y < dim) : (y += 1) {
            const row = px + y * stride;
            var x: usize = 0;
            while (x < dim) : (x += 1) row[x * 4 + 3] = 255;
        }
    }

    _ = win32.DeleteDC(dc);

    const ii = win32.ICONINFO{ .fIcon = 1, .xHotspot = 0, .yHotspot = 0, .hbmMask = mask, .hbmColor = color };
    return win32.CreateIconIndirect(&ii);
}

fn fillNid(nid: *win32.NOTIFYICONDATAW, hwnd: win32.HWND, flags: u32) void {
    nid.* = std.mem.zeroes(win32.NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(win32.NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = TRAY_ID;
    nid.uFlags = flags;
}

/// Copy the tooltip for the current mode into `nid.szTip` and set the icon.
fn fillNidIcon(nid: *win32.NOTIFYICONDATAW) void {
    const is_english = g_mode.load(.monotonic);
    nid.hIcon = if (is_english) g_tray_icon_en else g_tray_icon_zh;
    var tip: [128]u16 = undefined;
    const n = win32.toUtf16(tip[0 .. tip.len - 1], if (is_english) TIP_EN else TIP_ZH);
    if (n != 0) @memcpy(nid.szTip[0..n], tip[0..n]);
}

fn trayAdd(hwnd: win32.HWND) void {
    if (g_tray_icon_zh == null and g_tray_icon_en == null) {
        log.write("tray: no icons could be drawn, not adding", .{});
        return;
    }
    var nid: win32.NOTIFYICONDATAW = undefined;
    fillNid(&nid, hwnd, win32.NIF_MESSAGE | win32.NIF_ICON | win32.NIF_TIP);
    nid.uCallbackMessage = WM_TRAY;
    fillNidIcon(&nid);
    const ok = win32.Shell_NotifyIconW(win32.NIM_ADD, &nid) != 0;
    g_tray_ready.store(ok, .monotonic);
    log.write("tray: NIM_ADD ok={} err={d}", .{ ok, win32.GetLastError() });
}

fn trayUpdate() void {
    if (!g_tray_ready.load(.monotonic)) return;
    const hwnd = g_tray_hwnd orelse return;
    var nid: win32.NOTIFYICONDATAW = undefined;
    fillNid(&nid, hwnd, win32.NIF_ICON | win32.NIF_TIP);
    fillNidIcon(&nid);
    _ = win32.Shell_NotifyIconW(win32.NIM_MODIFY, &nid);
}

fn trayRemove() void {
    if (!g_tray_ready.swap(false, .monotonic)) return;
    const hwnd = g_tray_hwnd orelse return;
    var nid: win32.NOTIFYICONDATAW = undefined;
    fillNid(&nid, hwnd, 0);
    _ = win32.Shell_NotifyIconW(win32.NIM_DELETE, &nid);
    log.write("tray: NIM_DELETE", .{});
}

/// Set the 中/英 state from the tray *menu*: like `trayClick`, it advances
/// `click_seq` so every window adopts the choice on its next poll.
fn trayChooseMode(is_english: bool) void {
    g_mode.store(is_english, .monotonic);
    _ = g_mode_seq.fetchAdd(1, .monotonic);
    _ = g_click_seq.fetchAdd(1, .monotonic);
    trayUpdate();
    log.write("tray: menu -> english={}", .{is_english});
}

/// Open `marin_settings.exe` next to this executable.
///
/// The engine runs elevated (its manifest says `requireAdministrator`), and a
/// non-elevated `CreateProcessW` of a binary that *requires* elevation fails
/// with ERROR_ELEVATION_REQUIRED — the same reason the TSF adapter has to
/// re-launch the engine through the shell. `marin_settings.exe` has no such
/// manifest, but going through the shell's "runas" verb is the one path that
/// is known to work from every integrity level, so it is used here too.
fn openSettings() void {
    const self = win32.modulePathOf(@ptrCast(&openSettings));
    const dir = win32.dirOf(self);
    if (dir.len == 0) {
        log.write("settings: cannot locate marin_engine.exe", .{});
        return;
    }
    var path_buf: [1024]u8 = undefined;
    const exe = std.fmt.bufPrint(&path_buf, "{s}\\marin_settings.exe", .{dir}) catch {
        log.write("settings: path too long", .{});
        return;
    };

    var wide: [1024]u16 = undefined;
    const n = win32.toUtf16(wide[0 .. wide.len - 1], exe);
    if (n == 0) return;
    wide[n] = 0;

    const rc = win32.ShellExecuteW(null, win32.L("runas"), wide[0..n :0].ptr, null, null, win32.SW_SHOW);
    // ShellExecuteW reports success as a value greater than 32.
    if (@intFromPtr(rc) <= win32.SE_ERR_SUCCESS) {
        log.write("settings: runas refused rc={}", .{@intFromPtr(rc)});
    } else {
        log.write("settings: launched", .{});
    }
}

/// Build the right-click menu and show it at the cursor. Returns when the user
/// has chosen or dismissed it; the menu is destroyed before returning.
fn trayMenuShow() void {
    const menu = win32.CreatePopupMenu();
    if (@intFromPtr(menu) == 0) return;
    defer _ = win32.DestroyMenu(menu);

    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_MODE_ZH, win32.L("切到中文"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_MODE_EN, win32.L("切到英文"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_WIDTH_FULL, win32.L("全角"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_WIDTH_HALF, win32.L("半角"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_TRAD_CN, win32.L("简体（zh-cn）"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_TRAD_TW, win32.L("繁体（zh-tw）"));
    _ = win32.AppendMenuW(menu, win32.MF_STRING, CMD_SETTINGS, win32.L("设置"));

    var pt: win32.POINT = undefined;
    if (win32.GetCursorPos(&pt) == 0) return;
    const chosen = win32.TrackPopupMenu(menu, win32.TPM_RETURNCMD | win32.TPM_LEFTBUTTON, pt.x, pt.y, 0, null, null);
    if (chosen == 0) return;

    const cmd: usize = @intCast(@max(chosen, 0));
    switch (cmd) {
        CMD_MODE_ZH => trayChooseMode(false),
        CMD_MODE_EN => trayChooseMode(true),
        CMD_WIDTH_FULL => g_width_full.store(true, .monotonic),
        CMD_WIDTH_HALF => g_width_full.store(false, .monotonic),
        CMD_TRAD_CN => g_trad_tw.store(false, .monotonic),
        CMD_TRAD_TW => g_trad_tw.store(true, .monotonic),
        CMD_SETTINGS => openSettings(),
        else => {},
    }
    trayUpdate();
}

fn trayWndProc(hwnd: win32.HWND, msg: u32, w: win32.WPARAM, l: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    switch (msg) {
        WM_TRAY => {
            // lParam's low word is the mouse message that happened over the
            // icon. Left click toggles 中/英; right click pops the menu.
            const ev: u32 = @truncate(@as(usize, @bitCast(l)));
            if (ev == win32.WM_LBUTTONUP) {
                trayClick();
            } else if (ev == win32.WM_RBUTTONUP) {
                trayMenuShow();
            }
            return 0;
        },
        TRAY_QUIT => {
            win32.PostQuitMessage(0);
            return 0;
        },
        else => {
            if (g_taskbar_msg != 0 and msg == g_taskbar_msg) {
                // Explorer restarted and forgot every icon it had.
                log.write("tray: TaskbarCreated, re-adding", .{});
                trayAdd(hwnd);
                return 0;
            }
            return win32.DefWindowProcW(hwnd, msg, w, l);
        },
    }
}

fn trayThread() void {
    log.write("tray: thread started", .{});
    const wc = win32.WNDCLASSEXW{
        .cbSize = @sizeOf(win32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = trayWndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = win32.GetModuleHandleW(null),
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = tray_class,
        .hIconSm = null,
    };
    // A second registration of the same class fails with ERROR_CLASS_ALREADY_
    // EXISTS, which is not an error here.
    if (win32.RegisterClassExW(&wc) == 0 and win32.GetLastError() != win32.ERROR_CLASS_ALREADY_EXISTS) {
        log.write("tray: RegisterClassExW failed err={d}", .{win32.GetLastError()});
        return;
    }
    const hwnd = win32.CreateWindowExW(0, tray_class, tray_title, win32.WS_POPUP, 0, 0, 0, 0, null, null, win32.GetModuleHandleW(null), null);
    if (@intFromPtr(hwnd) == 0) {
        log.write("tray: CreateWindowExW failed err={d}", .{win32.GetLastError()});
        return;
    }
    // Never shown: WS_POPUP without WS_VISIBLE. It exists to receive the
    // tray's callback messages and nothing else.
    g_tray_hwnd = hwnd;
    log.write("tray: window created hwnd={x}", .{@intFromPtr(hwnd)});
    g_taskbar_msg = win32.RegisterWindowMessageW(win32.L("TaskbarCreated"));
    g_tray_icon_zh = buildTrayIcon(GLYPH_ZH, win32.rgb(0x00, 0x78, 0xD4), win32.rgb(0x0B, 0x4F, 0x8A));
    log.write("tray: zh icon={x}", .{@intFromPtr(g_tray_icon_zh)});
    g_tray_icon_en = buildTrayIcon(GLYPH_EN, win32.rgb(0x6B, 0x72, 0x80), win32.rgb(0x3F, 0x46, 0x51));
    log.write("tray: en icon={x}", .{@intFromPtr(g_tray_icon_en)});
    trayAdd(hwnd);
    log.write("tray: added, entering message loop", .{});

    var msg: win32.MSG = undefined;
    while (win32.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
    // Reached only through TRAY_QUIT, which nothing posts today: the idle
    // watchdog deletes the icon and calls ExitProcess directly. The loop is
    // still here so the thread has a defined exit.
    log.write("tray: message loop ended", .{});
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    _ = init;
    log.write("engine: main entered", .{});
    g_alloc = g_debug_alloc.allocator();

    // Asked once, before anything else: the watchdog needs it to decide
    // whether this process may exit on idle, and a token's elevation never
    // changes while the process lives.
    g_elevated = win32.isElevated();
    log.write("engine: elevated={}", .{g_elevated});

    // Load the dictionaries before opening the pipe: the first client then
    // never waits on a half-initialised engine.
    g_zh = try chinese.make(g_alloc);
    log.write("engine: chinese ready", .{});
    g_en = try english.make(g_alloc);
    g_ja = try japanese.make(g_alloc);
    log.write("engine: all dictionaries ready", .{});

    // Built-in 英/日 gloss table. Small (a few hundred KB embedded), so it
    // loads with the dictionaries rather than on first use.
    g_gloss = translate.Table.init(g_alloc);
    if (g_gloss) |*t| log.write("engine: gloss table {d} entries", .{t.count()});

    // Per-user dictionary and frequencies from the last run, so words the
    // user committed before still rank first.
    userdata.loadAll(g_alloc, g_zh, g_en);

    const wd = try std.Thread.spawn(.{}, watchdog, .{});
    wd.detach();

    log.write("engine: dictionaries loaded, starting tray thread", .{});

    // The tray icon gets its own thread because it owns a message loop, and
    // the pipe accept loop below never returns to pump one. Losing this
    // thread costs the indicator, never the conversions.
    if (std.Thread.spawn(.{}, trayThread, .{})) |t| {
        t.detach();
        log.write("engine: tray thread spawned", .{});
    } else |_| {
        log.write("tray: thread spawn failed, no indicator", .{});
    }
    log.write("engine: entering pipe accept loop", .{});

    // The first instance is exclusive. If it cannot be created, another
    // engine already owns the name — exit quietly, it will serve the clients.
    var first = true;
    while (true) {
        var srv = pipe.Server.create(first) orelse break;
        first = false;

        if (!srv.accept()) {
            srv.close();
            continue;
        }

        _ = g_clients.fetchAdd(1, .monotonic);
        const t = std.Thread.spawn(.{}, serve, .{srv.handle}) catch {
            // No thread available: serve inline. Slower, still correct.
            serve(srv.handle);
            continue;
        };
        t.detach();
    }
}
