//! Candidate window: a pure layout/selection core plus a GDI shell.
//!
//! The core (Layout, Core) has no Win32 dependency and is what the unit tests
//! exercise. The shell is a top-most, non-activating popup that paints the
//! candidate list with GDI and can be driven either by the TSF service (which
//! positions it at the caret and never lets it take focus) or by the
//! standalone hook IME.
//!
//! GDI instead of Direct2D: the previous D2D/DirectWrite shell hand-declared
//! COM vtable offsets, and the factory call was missing its options argument,
//! so window creation failed (no candidate window at all). GDI needs no COM,
//! no vtable guessing, and draws CJK text with the system font fallback.

const std = @import("std");
const builtin = @import("builtin");
const win32 = @import("win32.zig");
const log = @import("log.zig");
const settings = @import("settings.zig");

pub const is_windows = builtin.os.tag == .windows;

/// The built-in English/Japanese gloss of one candidate, plus whether the
/// candidate is a user-dictionary word (Shift+digit may delete it).
pub const Gloss = struct {
    en: []const u8 = "",
    ja: []const u8 = "",
    pos: []const u8 = "",
    user: bool = false,
};

/// What the second (gloss) line of a row shows. `original` keeps the
/// candidate's own text; `en` and `ja` show its translation.
pub const GlossMode = enum {
    original,
    en,
    ja,

    /// 原文 → 英文 → 日文 → 原文.
    pub fn next(self: *const GlossMode) GlossMode {
        return switch (self.*) {
            .original => .en,
            .en => .ja,
            .ja => .original,
        };
    }
};

// ---------------------------------------------------------------------------
// Pure core: layout + selection
// ---------------------------------------------------------------------------

/// Row/column geometry for a candidate list, computed once per candidate set.
pub const Layout = struct {
    rows: u32,
    cols: u32,
    row_height: i32,
    h_pad: i32,
    w_pad: i32,

    /// Row-major grid, last row left-aligned. `candidate_count` of 0 yields a
    /// 1x1 (empty) layout so the size math never divides by zero.
    pub fn compute(candidate_count: usize, max_cols: u32, row_height: i32) Layout {
        const cols = if (candidate_count == 0)
            1
        else
            @min(max_cols, @as(u32, @intCast(candidate_count)));
        const n = @as(usize, @intCast(cols));
        const rows = @divFloor(candidate_count, n) + @as(usize, @intFromBool(candidate_count % n != 0));
        return .{ .rows = @intCast(@max(1, rows)), .cols = cols, .row_height = row_height, .h_pad = 4, .w_pad = 8 };
    }

    pub fn width(self: Layout, cell_width: i32) i32 {
        return @as(i32, @intCast(self.cols)) * cell_width + 2 * self.w_pad;
    }

    pub fn height(self: Layout) i32 {
        return @as(i32, @intCast(self.rows)) * self.row_height + 2 * self.h_pad;
    }

    /// (row, col) of a 0-based linear index.
    pub fn cellOf(self: Layout, index: usize) struct { row: u32, col: u32 } {
        const n = @as(usize, @intCast(self.cols));
        return .{ .row = @as(u32, @intCast(@divFloor(index, n))), .col = @as(u32, @intCast(index % n)) };
    }
};

/// The candidate-window selection state machine. Pure; no Win32.
pub const Core = struct {
    texts: []const []const u8,
    sel: usize = 0,

    pub fn init(texts: []const []const u8) Core {
        return .{ .texts = texts, .sel = 0 };
    }

    pub fn count(self: Core) usize {
        return self.texts.len;
    }

    /// The currently selected candidate, or null for an empty list.
    pub fn current(self: Core) ?[]const u8 {
        if (self.texts.len == 0) return null;
        if (self.sel >= self.texts.len) return self.texts[0];
        return self.texts[self.sel];
    }

    /// Move down one, wrapping to the top. No-op for an empty list.
    pub fn moveDown(self: *Core) void {
        if (self.texts.len == 0) return;
        self.sel = (self.sel + 1) % self.texts.len;
    }

    /// Move up one, wrapping to the bottom. No-op for an empty list.
    pub fn moveUp(self: *Core) void {
        if (self.texts.len == 0) return;
        self.sel = (self.sel + self.texts.len - 1) % self.texts.len;
    }

    /// Commit the current candidate (returns its text) without destroying the
    /// window; the caller pairs this with a window hide.
    pub fn commit(self: *Core) ?[]const u8 {
        return self.current();
    }

    pub fn size(self: Core, max_cols: u32, row_height: i32) Layout {
        return Layout.compute(self.count(), max_cols, row_height);
    }
};

// ---------------------------------------------------------------------------
// GDI shell
// ---------------------------------------------------------------------------

const ROW_HEIGHT: i32 = 24;
const CELL_WIDTH: i32 = 132;
/// One column: the candidate list is vertical (one row per candidate), which
/// is the layout every mainstream Chinese IME uses. The row is a horizontal
/// strip, so `MAX_COLS` bounds candidates per row and `-` / `+` page through
/// `PAGE_ROWS`-sized chunks when the engine answered with more.
pub const MAX_COLS: u32 = 9;
/// Bound on candidates shown at once. Nine, not ten: the digit keys pick rows
/// 1..9, so a tenth would be reachable only with the mouse — reported
/// 2026-10-31 ("候选框每一页上限为9"). The nine fit one horizontal row; with
/// more candidates than this the adapter pages.
pub const PAGE_ROWS: usize = 9;
/// Window width bounds for the auto-sizing vertical list: wide enough for
/// "1.候选", narrow enough not to cover the document, and capped so a single
/// pathological candidate cannot stretch the box across the screen.
const MIN_WIDTH: i32 = 96;
/// Wide enough for "1.我爱你" plus "phr. i love you  愛してる" without wrapping.
const MAX_WIDTH: i32 = 760;
/// Width of the mode toast / 英 badge (no candidate text to measure).
const MODE_WIDTH: i32 = 120;

// COLORREF is 0x00BBGGRR.
const COLOR_BG: u32 = 0x00FF_FFFF;
const COLOR_BORDER: u32 = 0x00A0_A0A0;
const COLOR_SELECTED: u32 = 0x00F0_D8C0;
const COLOR_TEXT: u32 = 0x0020_2020;
const COLOR_TEXT_SELECTED: u32 = 0x0000_0000;
/// The 英/日 gloss column: deliberately dimmer than the candidate, so the eye
/// still lands on the Chinese first.
const COLOR_GLOSS: u32 = 0x0080_8080;
const COLOR_GLOSS_SELECTED: u32 = 0x0040_4040;
/// Space between the candidate label and its gloss.
const GLOSS_GAP: i32 = 14;
/// Cap on the gloss column, so one long translation cannot push the window
/// across the screen. The rest is ellipsised.
const MAX_GLOSS_WIDTH: i32 = 320;

const class_name: [*:0]const u16 = win32.L("MarinCandidateW");
const title: [*:0]const u16 = win32.L("MarinIME");
const face_name: [*:0]const u16 = win32.L("Microsoft YaHei");

var class_registered: bool = false;

pub const App = struct {
    const Self = @This();

    hwnd: win32.HWND,
    font: ?win32.HFONT,
    core: Core,
    alloc: std.mem.Allocator,
    on_commit: ?*const fn (ctx: *anyopaque, text: []const u8) void,
    on_commit_ctx: ?*anyopaque,
    /// True only in the blocking `run` mode, which owns a message pump and
    /// therefore may post WM_QUIT. The TSF service leaves it false: posting a
    /// quit message there would tear down the host application's loop.
    handle_keys: bool,
    pos_x: i32,
    pos_y: i32,
    /// Linear index of the first candidate on screen. Zero unless the list is
    /// paged: it makes the painted numbers continue (11. 12. …) across pages
    /// and keeps digit selection (`1`–`9`) meaning what it says.
    base_index: usize = 0,
    /// When set, the window shows only this label (the 中/英 mode toast) and
    /// auto-hides on a one-shot timer. Points at a compile-time constant, so it
    /// stays valid for the window's lifetime.
    mode_label: ?[]const u8,
    /// Width to use while `mode_label` is set. A mode toast is narrow; the
    /// "候选N 为非记忆候选，无法删除" notice is not, and it has to be measured
    /// from the label rather than guessed.
    mode_width: i32 = MODE_WIDTH,
    /// Parallel to `core.texts`: the gloss drawn to the right of each row.
    /// Empty entries draw nothing, which is the case for English/Japanese
    /// readings and for words the built-in table does not know.
    glosses: []const Gloss = &.{},
    /// Settings snapshot: whether the gloss column is drawn at all. Read from
    /// `settings.cached()` on every refresh so a change in the settings app
    /// takes effect within half a second, without restarting anything.
    show_glosses: bool = true,
    /// Which text the gloss line shows. Ctrl cycles 原文 → 英文 → 日文 → 原文;
    /// `original` leaves the candidate text itself on the gloss line (the
    /// reading stays on its own line above), so it is never mixed with a
    /// translation.
    gloss_mode: GlossMode = .original,
    /// The reading being converted, drawn on its own line above the candidates.
    /// Empty when the caller has not supplied one.
    reading: []const u8 = "",
    /// Width (px) of the widest gloss on the current page, measured alongside
    /// the labels in `measureWidth`. Each cell's gloss is pinned to its own
    /// right edge, so it needs this number rather than the obsolete fixed
    /// 132px cell.
    gloss_col_w: i32 = 0,
    /// Pixel width of one candidate cell. Each cell holds one candidate, so the
    /// cell is as wide as the longest label + gap + gloss, and all cells on the
    /// row share it.
    cell_w: i32 = CELL_WIDTH,
    /// Scratch for `glossText`, which must return a slice that lives until the
    /// next paint.
    gloss_buf: [192]u8 = undefined,
    /// Non-null while a mode-toast timer is pending; cleared on WM_TIMER.
    mode_timer: ?usize,
    /// When true the mode label is a persistent badge (the English-mode
    /// indicator): no auto-hide timer runs and keystrokes must not clear it.
    /// Only `hideModeToast` or a real candidate display resets it.
    mode_sticky: bool = false,
    /// Set once WM_DESTROY fired; close()/destroy() stay safe afterwards.
    destroyed: bool = false,

    /// The window class is process-wide and single-instance, so the stateless
    /// wndProc reaches its App through this module pointer.
    var global_app: ?*Self = null;

    fn wndProc(hwnd: win32.HWND, msg: u32, w: win32.WPARAM, l: win32.LPARAM) callconv(.winapi) win32.LRESULT {
        const app = global_app orelse return win32.DefWindowProcW(hwnd, msg, w, l);
        switch (msg) {
            win32.WM_ERASEBKGND => return 1,
            win32.WM_PAINT => {
                var ps: win32.PAINTSTRUCT = undefined;
                const hdc = win32.BeginPaint(hwnd, &ps);
                app.paint(hdc);
                _ = win32.EndPaint(hwnd, &ps);
                return 0;
            },
            win32.WM_KEYDOWN => {
                if (!app.handle_keys) return win32.DefWindowProcW(hwnd, msg, w, l);
                switch (w) {
                    win32.VK_CONTROL => {
                        // Ctrl cycles which text the gloss line shows:
                        // 原文 → 英文 → 日文 → 原文.
                        app.cycleGloss();
                        return 0;
                    },
                    win32.VK_UP => app.core.moveUp(),
                    win32.VK_DOWN => app.core.moveDown(),
                    win32.VK_RETURN => {
                        if (app.core.commit()) |text| {
                            if (app.on_commit) |cb| cb(app.on_commit_ctx.?, text);
                        }
                        app.hide();
                        return 0;
                    },
                    win32.VK_ESCAPE => {
                        app.hide();
                        return 0;
                    },
                    else => return win32.DefWindowProcW(hwnd, msg, w, l),
                }
                app.invalidate();
                return 0;
            },
            win32.WM_DESTROY => {
                app.destroyed = true;
                global_app = null;
                if (app.handle_keys) win32.PostQuitMessage(0);
                return 0;
            },
            win32.WM_TIMER => {
                // Auto-hide the 中/英 mode toast.
                app.hideModeToast();
                return 0;
            },
            else => return win32.DefWindowProcW(hwnd, msg, w, l),
        }
    }

    fn invalidate(self: *Self) void {
        _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    /// Advance the gloss display one step and repaint. Ctrl-only key; the
    /// reading itself is never touched, so it stays on the top line.
    pub fn cycleGloss(self: *Self) void {
        self.gloss_mode = self.gloss_mode.next();
        self.invalidate();
    }

    /// Draw every candidate into `hdc` (the window's own paint DC).
    fn paint(self: *Self, hdc: win32.HDC) void {
        var rc: win32.RECT = undefined;
        _ = win32.GetClientRect(self.hwnd, &rc);

        if (win32.CreateSolidBrush(COLOR_BG)) |bg| {
            _ = win32.FillRect(hdc, &rc, bg);
            _ = win32.DeleteObject(bg);
        }
        if (win32.CreateSolidBrush(COLOR_BORDER)) |br| {
            _ = win32.FrameRect(hdc, &rc, br);
            _ = win32.DeleteObject(br);
        }

        _ = win32.SetBkMode(hdc, win32.TRANSPARENT);
        if (self.font) |f| _ = win32.SelectObject(hdc, f);

        // Mode toast (中/英): a single centered glyph, no candidate grid.
        if (self.mode_label) |label| {
            _ = win32.SetTextColor(hdc, COLOR_TEXT);
            var wide: [16]u16 = undefined;
            const n = win32.toUtf16(&wide, label);
            if (n != 0) {
                var text_rc = rc;
                text_rc.left += 6;
                text_rc.right -= 6;
                _ = win32.DrawTextW(hdc, &wide, @intCast(n), &text_rc, win32.DT_CENTER | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
            }
            return;
        }

        const layout = self.core.size(MAX_COLS, ROW_HEIGHT);

        // Line 1: the reading itself (`pin'yin`), alone on its own row.
        if (self.reading.len > 0) {
            _ = win32.SetTextColor(hdc, COLOR_TEXT);
            var rbuf: [128]u16 = undefined;
            const rn = win32.toUtf16(&rbuf, self.reading);
            if (rn != 0) {
                var header_rc = win32.RECT{ .left = rc.left + layout.w_pad, .top = layout.w_pad, .right = rc.right - layout.w_pad, .bottom = layout.w_pad + ROW_HEIGHT };
                _ = win32.DrawTextW(hdc, &rbuf, @intCast(rn), &header_rc, win32.DT_LEFT | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX | win32.DT_END_ELLIPSIS);
            }
        }

        const header_h = if (self.reading.len > 0) ROW_HEIGHT else 0;
        const top0 = layout.w_pad + header_h;
        for (0..self.core.count()) |i| {
            const cell = layout.cellOf(i);
            const left = rc.left + layout.w_pad + @as(i32, @intCast(cell.col)) * self.cell_w;
            const top = top0 + @as(i32, @intCast(cell.row)) * ROW_HEIGHT;
            var row_rc = win32.RECT{ .left = left, .top = top, .right = left + self.cell_w, .bottom = top + ROW_HEIGHT };

            const selected = (i == self.core.sel);
            if (selected) {
                if (win32.CreateSolidBrush(COLOR_SELECTED)) |br| {
                    _ = win32.FillRect(hdc, &row_rc, br);
                    _ = win32.DeleteObject(br);
                }
            }
            _ = win32.SetTextColor(hdc, if (selected) COLOR_TEXT_SELECTED else COLOR_TEXT);

            // "1.候选" — the digit prefix matches the commit-by-digit keys.
            // `base_index` keeps the numbering continuous across pages, so a
            // paged list reads 11. 12. … instead of restarting at 1.
            var utf8_buf: [96]u8 = undefined;
            const label = std.fmt.bufPrint(&utf8_buf, "{d}.{s}", .{ self.base_index + i + 1, self.core.texts[i] }) catch self.core.texts[i];
            var wide: [96]u16 = undefined;
            const n = win32.toUtf16(&wide, label);
            if (n == 0) continue;

            // Label and gloss share the cell: the label is left-aligned and the
            // gloss is right-aligned, with `GLOSS_GAP` between them.
            const bounds = self.cellBounds(row_rc.right);

            var text_rc = row_rc;
            text_rc.left += 6;
            text_rc.right = @min(text_rc.left + 4, bounds.label_right);
            _ = win32.DrawTextW(hdc, &wide, @intCast(n), &text_rc, win32.DT_LEFT | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX | win32.DT_END_ELLIPSIS);

            // The gloss sits at the right edge of its cell, dimmed.
            const gloss_text = self.glossText(i);
            if (gloss_text.len == 0) continue;
            var gbuf: [192]u8 = undefined;
            const gl = std.fmt.bufPrint(&gbuf, "{s}", .{gloss_text}) catch gloss_text;
            var gwide: [192]u16 = undefined;
            const gn = win32.toUtf16(&gwide, gl);
            if (gn == 0) continue;
            _ = win32.SetTextColor(hdc, if (selected) COLOR_GLOSS_SELECTED else COLOR_GLOSS);
            var gloss_rc = row_rc;
            gloss_rc.left = @max(row_rc.left + 6, bounds.gloss_left);
            gloss_rc.right -= 6;
            _ = win32.DrawTextW(hdc, &gwide, @intCast(gn), &gloss_rc, win32.DT_RIGHT | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX | win32.DT_END_ELLIPSIS);
        }
    }

    /// Where the label band ends and the gloss band begins inside a cell.
    /// `cell_w` was measured as label + `GLOSS_GAP` + gloss, so `gloss_left` is
    /// always at least `label_right + GLOSS_GAP` and the two never overlap —
    /// the old shared gloss column let a long gloss eat the label.
    pub fn cellBounds(self: *const Self, cell_right: i32) struct { label_right: i32, gloss_left: i32 } {
        const label_right = cell_right - self.gloss_col_w - GLOSS_GAP;
        return .{ .label_right = label_right, .gloss_left = @max(cell_right - self.gloss_col_w, label_right + GLOSS_GAP) };
    }

    /// The gloss line for candidate `i` under the current Ctrl state:
    /// `phr. i love you` or `phr. 愛してる`, or "" in 原文 mode. Empty when
    /// there is no gloss or the feature is switched off.
    pub fn glossText(self: *Self, i: usize) []const u8 {
        if (!self.show_glosses) return "";
        if (i >= self.glosses.len) return "";
        const g = self.glosses[i];
        const lang = switch (self.gloss_mode) {
            .original => return "",
            .en => g.en,
            .ja => g.ja,
        };
        if (lang.len == 0) return "";
        const buf = &self.gloss_buf;
        if (g.pos.len > 0) {
            return std.fmt.bufPrint(buf, "{s}. {s}", .{ g.pos, lang }) catch "";
        }
        return std.fmt.bufPrint(buf, "{s}", .{ lang }) catch "";
    }

    /// Width of the candidate label and the gloss, in pixels, measured with the
    /// window's own font. `DT_CALCRECT` draws nothing and just fills the
    /// rectangle with the text's extent, which is the only way to size the row
    /// to its content without a second GDI API.
    fn measureColumns(self: *Self, dc: win32.HDC) struct { label: i32, gloss: i32 } {
        var widest_label: i32 = 0;
        var widest_gloss: i32 = 0;
        for (self.core.texts, 0..) |t, i| {
            var utf8_buf: [96]u8 = undefined;
            const label = std.fmt.bufPrint(&utf8_buf, "{d}.{s}", .{ self.base_index + i + 1, t }) catch continue;
            var wide: [96]u16 = undefined;
            const n = win32.toUtf16(&wide, label);
            if (n == 0) continue;
            var rc = win32.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            const h = win32.DrawTextW(dc, &wide, @intCast(n), &rc, win32.DT_CALCRECT | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
            if (h > 0 and rc.right - rc.left > widest_label) widest_label = rc.right - rc.left;

            const gt = self.glossText(i);
            if (gt.len == 0) continue;
            var gwide: [192]u16 = undefined;
            const gn = win32.toUtf16(&gwide, gt);
            if (gn == 0) continue;
            var grc = win32.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            const gh = win32.DrawTextW(dc, &gwide, @intCast(gn), &grc, win32.DT_CALCRECT | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
            if (gh > 0 and grc.right - grc.left > widest_gloss) widest_gloss = grc.right - grc.left;
        }
        return .{ .label = widest_label, .gloss = @min(widest_gloss, MAX_GLOSS_WIDTH) };
    }

    /// The width of one candidate cell: the widest label plus the widest gloss,
    /// separated by `GLOSS_GAP`. Every cell on the row shares it, so a label
    /// never runs into the gloss of the cell to its right either. Also records
    /// the gloss width so `paint` can right-align the gloss inside the cell.
    fn measureWidth(self: *Self) i32 {
        const cols = self.core.size(MAX_COLS, ROW_HEIGHT);
        const dc = win32.CreateCompatibleDC(null) orelse return CELL_WIDTH;
        defer _ = win32.DeleteDC(dc);
        if (self.font) |f| _ = win32.SelectObject(dc, f);
        const m = self.measureColumns(dc);
        self.gloss_col_w = m.gloss;
        var cell = m.label + 2 * cols.w_pad + 4;
        if (m.gloss > 0) cell += GLOSS_GAP + m.gloss;
        // Keep the cells square-ish when the list is short, so the row does not
        // come out narrower than `MIN_WIDTH`.
        const min_cell = @divCeil(@as(usize, @intCast(MIN_WIDTH - 2 * cols.w_pad)), @as(usize, @intCast(cols.cols)));
        cell = @max(cell, @as(i32, @intCast(min_cell)));
        self.cell_w = cell;
        return @min(cell * @as(i32, @intCast(cols.cols)) + 2 * cols.w_pad, MAX_WIDTH);
    }

    /// Keep the proposed top-left so the window stays on the caret's monitor.
    ///
    /// The anchor `(pos_x, pos_y)` is where the box *would* go (just under the
    /// caret). When that spills past the work area (the typing box sits at the
    /// bottom edge, or hard against the right edge) the box is flipped to the
    /// other side of the caret - above it, or to its left - exactly like every
    /// other mainstream Chinese IME. A flip that still leaves the screen is
    /// clamped to the nearest work-area edge so the box is never lost.
    fn clampToScreen(self: *Self, w: i32, h: i32) void {
        if (!is_windows) return;
        const pt = win32.POINT{ .x = self.pos_x, .y = self.pos_y };
        const mon = win32.MonitorFromPoint(pt, win32.MONITOR_DEFAULTTONEAREST);
        if (@intFromPtr(mon) == 0) return;
        var mi: win32.MONITORINFO = std.mem.zeroes(win32.MONITORINFO);
        mi.cbSize = @sizeOf(win32.MONITORINFO);
        if (win32.GetMonitorInfoW(mon, &mi) == 0) return;
        const wa = mi.rcWork;

        // Horizontal: overflowing the right edge -> flip to the LEFT of the
        // caret (its right edge lands where the caret was). Still off the left
        // edge -> clamp to the left edge.
        if (self.pos_x + w > wa.right) {
            const flipped = self.pos_x - w;
            self.pos_x = if (flipped >= wa.left) flipped else wa.left;
        } else if (self.pos_x < wa.left) {
            self.pos_x = wa.left;
        }
        // Vertical: overflowing the bottom edge -> flip ABOVE the caret. Still
        // off the top edge -> clamp to the top edge.
        if (self.pos_y + h > wa.bottom) {
            const flipped = self.pos_y - h;
            self.pos_y = if (flipped >= wa.top) flipped else wa.top;
        } else if (self.pos_y < wa.top) {
            self.pos_y = wa.top;
        }
    }

    /// Move and resize the window to the layout of the current candidate set.
    fn resize_to_fit(self: *Self) void {
        const layout = self.core.size(MAX_COLS, ROW_HEIGHT);
        // An empty list means a mode toast or badge: there is no candidate
        // text to measure, so use the width its label needs.
        const w = if (self.core.texts.len == 0) self.mode_width else self.measureWidth();
        // The reading's own line sits above the candidate rows.
        const header_h = if (self.reading.len > 0) ROW_HEIGHT else 0;
        const h = layout.height() + header_h;
        self.clampToScreen(w, h);
        _ = win32.MoveWindow(self.hwnd, self.pos_x, self.pos_y, w, h, 1);
        log.write("cw.resize_to_fit pos=({d},{d}) size=({d}x{d}) base={d}", .{ self.pos_x, self.pos_y, w, h, self.base_index });
    }

    /// Replace the candidate set, reset the selection to the first, and resize.
    pub fn set_candidates(self: *Self, texts: []const []const u8, reading: []const u8) void {
        self.set_candidates_at(texts, 0, reading);
    }

    /// Replace the candidate set with a *page* of it: `base` is the linear
    /// index of `texts[0]`, so the painted numbers continue across pages.
    pub fn set_candidates_at(self: *Self, texts: []const []const u8, base: usize, reading: []const u8) void {
        self.set_page(texts, &.{}, base, reading);
    }

    /// Replace the page *and* its glosses. `glosses` may be shorter than
    /// `texts` (or empty); a missing entry simply draws nothing. `reading` is
    /// the pinyin text drawn on the line above the candidates.
    pub fn set_page(self: *Self, texts: []const []const u8, glosses: []const Gloss, base: usize, reading: []const u8) void {
        // Real candidates supersede any mode toast or badge: cancel its timer
        // so it does not hide the window out from under the list.
        if (self.mode_timer) |t| {
            _ = win32.KillTimer(self.hwnd, t);
            self.mode_timer = null;
        }
        self.mode_label = null;
        self.mode_sticky = false;
        self.core.texts = texts;
        self.glosses = glosses;
        self.show_glosses = settings.cached().translate;
        self.reading = reading;
        self.core.sel = 0;
        self.base_index = base;
        if (self.destroyed) return;
        self.resize_to_fit();
        self.invalidate();
    }

    /// Place the window's top-left corner at (x, y) in screen pixels. Used to
    /// park it just under the caret.
    pub fn set_position(self: *Self, x: i32, y: i32) void {
        if (self.destroyed) return;
        if (self.pos_x == x and self.pos_y == y) return;
        self.pos_x = x;
        self.pos_y = y;
        self.resize_to_fit();
    }

    pub fn show(self: *Self) void {
        if (self.destroyed) return;
        // A toast or badge never outlives a real candidate display.
        if (self.mode_timer) |t| {
            _ = win32.KillTimer(self.hwnd, t);
            self.mode_timer = null;
        }
        self.mode_label = null;
        self.mode_sticky = false;
        const r = win32.ShowWindow(self.hwnd, win32.SW_SHOWNOACTIVATE);
        _ = win32.UpdateWindow(self.hwnd);
        var rc: win32.RECT = undefined;
        _ = win32.GetWindowRect(self.hwnd, &rc);
        log.write("cw.show hwnd={x} ret={d} visible={d} rect=({d},{d})-({d},{d}) n={d}", .{
            @intFromPtr(self.hwnd),
            r,
            win32.IsWindowVisible(self.hwnd),
            rc.left,
            rc.top,
            rc.right,
            rc.bottom,
            self.core.count(),
        });
    }

    pub fn hide(self: *Self) void {
        if (self.destroyed) return;
        _ = win32.ShowWindow(self.hwnd, win32.SW_HIDE);
    }

    /// Show a brief, self-hiding toast carrying `label` (e.g. "中"/"英") to
    /// confirm the input mode changed. Reuses the same top-most window as the
    /// candidate list; a one-shot timer hides it. Falls back to a persistent
    /// box if the timer cannot be created — the next keystroke still hides it.
    pub fn flash_mode(self: *Self, label: []const u8) void {
        if (self.destroyed) return;
        self.mode_sticky = false;
        self.mode_label = label;
        self.mode_width = MODE_WIDTH;
        self.core.texts = empty_texts;
        self.glosses = &.{};
        self.core.sel = 0;
        self.resize_to_fit();
        self.invalidate();
        _ = win32.ShowWindow(self.hwnd, win32.SW_SHOWNOACTIVATE);
        _ = win32.UpdateWindow(self.hwnd);
        if (self.mode_timer == null) {
            self.mode_timer = win32.SetTimer(self.hwnd, 1, 700, null);
            if (self.mode_timer == 0) self.mode_timer = null;
        }
        log.write("cw.flash_mode '{s}' timer={?d}", .{ label, self.mode_timer });
    }

    /// Show a message for a moment — the "候选3 为非记忆候选，无法删除"
    /// notice. Same window, measured to the text so a full sentence fits, and
    /// hidden by a one-shot timer. Nothing here is a candidate, so the list is
    /// cleared: the user's reading is still open and the next keystroke redraws
    /// the real candidates.
    pub fn flash_message(self: *Self, label: []const u8) void {
        if (self.destroyed) return;
        self.mode_sticky = false;
        self.mode_label = label;
        self.mode_width = self.measureTextWidth(label) + 24;
        self.core.texts = empty_texts;
        self.glosses = &.{};
        self.core.sel = 0;
        self.resize_to_fit();
        self.invalidate();
        _ = win32.ShowWindow(self.hwnd, win32.SW_SHOWNOACTIVATE);
        _ = win32.UpdateWindow(self.hwnd);
        if (self.mode_timer) |t| _ = win32.KillTimer(self.hwnd, t);
        self.mode_timer = win32.SetTimer(self.hwnd, 1, 1600, null);
        if (self.mode_timer == 0) self.mode_timer = null;
        log.write("cw.flash_message '{s}' width={d}", .{ label, self.mode_width });
    }

    /// Pixel width of `text` in the window's font.
    fn measureTextWidth(self: *Self, text: []const u8) i32 {
        const dc = win32.CreateCompatibleDC(null) orelse return MODE_WIDTH;
        defer _ = win32.DeleteDC(dc);
        if (self.font) |f| _ = win32.SelectObject(dc, f);
        var wide: [256]u16 = undefined;
        const n = win32.toUtf16(&wide, text);
        if (n == 0) return MODE_WIDTH;
        var rc = win32.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        _ = win32.DrawTextW(dc, &wide, @intCast(n), &rc, win32.DT_CALCRECT | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
        return @min(@max(rc.right - rc.left, MODE_WIDTH), MAX_WIDTH);
    }

    /// True while a 中/英 mode toast or badge is on screen. Lets the TSF
    /// adapter clear a transient toast on the next keystroke without a
    /// redundant HideWindow each time.
    pub fn showingToast(self: *Self) bool {
        return self.mode_label != null;
    }

    /// Show a persistent 中/英 badge with no auto-hide timer. This is the
    /// English-mode indicator: English input has no candidate window, so a
    /// 700 ms toast would leave the user with no visible mode state at all
    /// (every keystroke in English mode used to clear it). The badge stays
    /// until the mode changes (`hideModeToast`) or real candidates supersede
    /// it (`show` / `set_candidates`).
    pub fn set_mode_badge(self: *Self, label: []const u8) void {
        if (self.destroyed) return;
        if (self.mode_timer) |t| {
            _ = win32.KillTimer(self.hwnd, t);
            self.mode_timer = null;
        }
        self.mode_sticky = true;
        self.mode_label = label;
        self.mode_width = MODE_WIDTH;
        self.core.texts = empty_texts;
        self.glosses = &.{};
        self.core.sel = 0;
        self.resize_to_fit();
        self.invalidate();
        _ = win32.ShowWindow(self.hwnd, win32.SW_SHOWNOACTIVATE);
        _ = win32.UpdateWindow(self.hwnd);
        log.write("cw.set_mode_badge '{s}' sticky=1", .{label});
    }

    /// Hide the mode toast/badge and cancel its pending timer.
    pub fn hideModeToast(self: *Self) void {
        if (self.mode_timer) |t| {
            _ = win32.KillTimer(self.hwnd, t);
            self.mode_timer = null;
        }
        self.mode_sticky = false;
        if (self.mode_label != null) {
            self.mode_label = null;
            self.invalidate();
        }
        _ = win32.ShowWindow(self.hwnd, win32.SW_HIDE);
    }

    /// Move the selection from the hook. `dir` < 0 moves up, > 0 down.
    pub fn navigate(self: *Self, dir: i32) void {
        if (dir < 0) self.core.moveUp() else self.core.moveDown();
        self.invalidate();
    }

    /// Force the highlight onto `index` (the TSF service owns the selection
    /// there and pushes it down here) and repaint.
    pub fn select(self: *Self, index: usize) void {
        if (self.core.texts.len == 0) return;
        self.core.sel = if (index < self.core.texts.len) index else 0;
        self.invalidate();
    }

    /// The currently selected candidate text, or null for an empty set.
    pub fn selected_text(self: *Self) ?[]const u8 {
        return self.core.current();
    }

    /// Destroy the window (idempotent).
    pub fn close(self: *Self) void {
        if (self.destroyed) return;
        _ = win32.DestroyWindow(self.hwnd);
        self.destroyed = true;
    }

    /// Release the font and free the App. Call close() first.
    pub fn destroy(self: *Self) void {
        if (self.font) |f| {
            _ = win32.DeleteObject(f);
            self.font = null;
        }
        if (global_app == self) global_app = null;
        self.alloc.destroy(self);
    }
};

/// Empty candidate set used by `open` until the first set_candidates.
const empty_texts: []const []const u8 = &.{};

/// Create a hidden candidate window and return the App that drives it.
pub fn open(alloc: std.mem.Allocator) !*App {
    if (!is_windows) return error.NotWindows;

    if (!class_registered) {
        const wc = win32.WNDCLASSEXW{
            .cbSize = @sizeOf(win32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = App.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = win32.GetModuleHandleW(null),
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = null,
        };
        // A second call for an already-registered class fails harmlessly.
        const rc_reg = win32.RegisterClassExW(&wc);
        log.write("cw.open RegisterClassExW={d} err={d}", .{ rc_reg, win32.GetLastError() });
        if (rc_reg == 0) return error.HResult;
        class_registered = true;
    }

    const ex = win32.WS_EX_TOPMOST | win32.WS_EX_NOACTIVATE | win32.WS_EX_TOOLWINDOW;
    const hwnd = win32.CreateWindowExW(
        ex,
        class_name,
        title,
        win32.WS_POPUP,
        100,
        300,
        200,
        ROW_HEIGHT + 8,
        null,
        null,
        win32.GetModuleHandleW(null),
        null,
    );
    if (@intFromPtr(hwnd) == 0) {
        log.write("cw.open CreateWindowExW FAILED err={d}", .{win32.GetLastError()});
        return error.HResult;
    }

    const app = try alloc.create(App);
    app.* = .{
        .hwnd = hwnd,
        .font = win32.CreateFontW(-16, 0, 0, 0, win32.FW_NORMAL, 0, 0, 0, win32.DEFAULT_CHARSET, 0, 0, win32.CLEARTYPE_QUALITY, 0, face_name),
        .core = Core.init(empty_texts),
        .alloc = alloc,
        .on_commit = null,
        .on_commit_ctx = null,
        .handle_keys = false,
        .pos_x = 100,
        .pos_y = 300,
        .mode_label = null,
        .mode_timer = null,
    };
    if (app.font == null) {
        log.write("cw.open CreateFontW FAILED err={d}", .{win32.GetLastError()});
        _ = win32.DestroyWindow(hwnd);
        alloc.destroy(app);
        return error.HResult;
    }
    log.write("cw.open ok hwnd={x}", .{@intFromPtr(hwnd)});
    App.global_app = app;
    return app;
}

/// Create the candidate window over `candidates`, show it, and pump messages
/// until the user commits (Enter) or cancels (Esc). `on_commit`, if non-null,
/// is called with the committed UTF-8 text before the window hides.
pub fn run(candidates: []const []const u8, alloc: std.mem.Allocator, on_commit: ?*const fn (ctx: *anyopaque, text: []const u8) void, on_commit_ctx: ?*anyopaque) !void {
    if (!is_windows) return;

    const app = try open(alloc);
    app.handle_keys = true;
    app.on_commit = on_commit;
    app.on_commit_ctx = on_commit_ctx;
    app.set_candidates(candidates, "");
    app.show();

    var msg: win32.MSG = undefined;
    while (win32.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }

    app.close();
    app.destroy();
}

// ---------------------------------------------------------------------------
// Tests (core only — no display needed).
// ---------------------------------------------------------------------------

test "layout: empty list is a 1x1 with positive size" {
    const l = Layout.compute(0, 4, 26);
    try std.testing.expectEqual(@as(u32, 1), l.cols);
    try std.testing.expectEqual(@as(u32, 1), l.rows);
    try std.testing.expect(l.width(130) > 0);
    try std.testing.expect(l.height() > 0);
}

test "layout: wraps at max_cols with a left-aligned last row" {
    const l = Layout.compute(10, 4, 26);
    try std.testing.expectEqual(@as(u32, 4), l.cols);
    try std.testing.expectEqual(@as(u32, 3), l.rows);
    try std.testing.expectEqual(@as(u32, 2), l.cellOf(8).row);
    try std.testing.expectEqual(@as(u32, 0), l.cellOf(8).col);
    try std.testing.expectEqual(@as(u32, 1), l.cellOf(9).col);
}

test "layout: the candidate list is one horizontal row" {
    // Nine candidates fill one row; a tenth wraps to a second row.
    const l = Layout.compute(9, MAX_COLS, 26);
    try std.testing.expectEqual(@as(u32, 9), l.cols);
    try std.testing.expectEqual(@as(u32, 1), l.rows);
    try std.testing.expectEqual(@as(u32, 0), l.cellOf(8).row);
    try std.testing.expectEqual(@as(u32, 8), l.cellOf(8).col);
    const l2 = Layout.compute(10, MAX_COLS, 26);
    try std.testing.expectEqual(@as(u32, 9), l2.cols);
    try std.testing.expectEqual(@as(u32, 2), l2.rows);
    try std.testing.expectEqual(@as(u32, 1), l2.cellOf(9).row);
    try std.testing.expectEqual(@as(u32, 0), l2.cellOf(9).col);
    // One row is wider than it is tall.
    try std.testing.expect(l.height() < l.width(CELL_WIDTH));
    // Paging exists because a page is smaller than the engine's answer.
    // 512 is `protocol.max_candidates`; this module does not import the
    // protocol, so the number is repeated here rather than derived.
    try std.testing.expect(PAGE_ROWS < 512);
}

test "cell bounds: the gloss starts after the label with the gap" {
    // Reproduces the reported overlap: a long 英/日 gloss used to eat the
    // candidate label. The gloss band must start no earlier than the label
    // band's end plus `GLOSS_GAP`.
    var app: App = undefined;
    app.gloss_col_w = 320;
    const cell_right = 400;
    const b = app.cellBounds(cell_right);
    try std.testing.expectEqual(cell_right - 320 - GLOSS_GAP, b.label_right);
    try std.testing.expect(b.gloss_left >= b.label_right + GLOSS_GAP);

    // Zero gloss width: the gap alone still separates the bands.
    app.gloss_col_w = 0;
    const z = app.cellBounds(cell_right);
    try std.testing.expect(z.gloss_left >= z.label_right + GLOSS_GAP);
}

test "gloss mode: Ctrl cycles 原文 → 英文 → 日文 → 原文" {
    const glosses = [_]Gloss{ .{ .en = "i love you", .ja = "愛してる", .pos = "phr" } };
    var app: App = undefined;
    app.glosses = &glosses;
    app.show_glosses = true;
    app.gloss_mode = .original;

    // 原文: no gloss text at all (the reading owns its own line).
    try std.testing.expectEqualStrings("", app.glossText(0));

    app.gloss_mode = .en;
    try std.testing.expectEqualStrings("phr. i love you", app.glossText(0));

    app.gloss_mode = .ja;
    try std.testing.expectEqualStrings("phr. 愛してる", app.glossText(0));

    // `next` wraps back to 原文 and the cycle repeats.
    app.gloss_mode = .ja;
    app.gloss_mode = app.gloss_mode.next();
    try std.testing.expectEqual(@as(GlossMode, .original), app.gloss_mode);
    try std.testing.expectEqualStrings("", app.glossText(0));
    app.gloss_mode = app.gloss_mode.next();
    try std.testing.expectEqual(@as(GlossMode, .en), app.gloss_mode);
    app.gloss_mode = app.gloss_mode.next();
    try std.testing.expectEqual(@as(GlossMode, .ja), app.gloss_mode);
}

test "core: moveDown/moveUp wrap and empty lists are inert" {
    const texts = [_][]const u8{ "a", "b", "c" };
    var c = Core.init(&texts);
    c.moveUp();
    try std.testing.expectEqualStrings("c", c.current().?);
    c.moveDown();
    try std.testing.expectEqualStrings("a", c.current().?);

    const none = [_][]const u8{};
    var e = Core.init(&none);
    e.moveDown();
    try std.testing.expect(e.current() == null);
    try std.testing.expect(e.commit() == null);
}

test "core: commit returns the selected text" {
    const texts = [_][]const u8{ "hello", "help", "helmet" };
    var c = Core.init(&texts);
    c.moveDown();
    try std.testing.expectEqualStrings("help", c.commit().?);
}
