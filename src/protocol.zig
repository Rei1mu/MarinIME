//! Wire format between the thin TSF adapter (loaded inside the app process)
//! and the x64 engine (`marin_engine.exe`).
//!
//! The split exists for one reason: a keyboard TIP is an in-proc COM server,
//! so a 64-bit DLL is never loaded into a 32-bit host. Rather than maintain
//! two copies of the language stack, everything expensive — the dictionaries
//! and the three converters — lives in a single x64 engine process, and the
//! DLL stays small enough to compile for either bitness unchanged.
//!
//! The protocol is deliberately **stateless**: the adapter owns the reading
//! buffer, the candidate list, the selection and the candidate window; the
//! engine only answers "given this reading, what are the candidates?". That
//! keeps one engine usable by every app at once, and it means a dropped
//! connection costs nothing but a retry — there is no session to rebuild.
//!
//! Both messages are fixed-size PODs, so a message-mode pipe delivers exactly
//! one struct per read and neither side needs framing.
//!
//! Two messages are not conversions at all: `set_mode` / `get_mode` carry the
//! 中/英 state between the adapter and the engine, whose tray icon is the
//! bottom-right indicator. See `Kind` and the `mode` / `click_seq` fields.

const std = @import("std");

/// Bumped whenever the struct layouts below change. The engine refuses a
/// request whose version it does not know, so a stale DLL left in a host
/// process cannot corrupt a freshly rebuilt engine.
///
/// v3: `max_candidates` grew from 10 to 30 (the candidate window is a
/// vertical list now, paged with `-` / `+`), and `Request` carries the
/// committed text alongside the reading so `learn` can record *which*
/// candidate the user chose for *which* pinyin.
///
/// v4: `Reply` carries the reading as the composition should display it —
/// the syllables joined by `'` (`aw` shows as `a'w`). The adapter has no
/// syllable table, so only the engine can compute it; a v3 engine that
/// cannot simply leaves the field empty and the adapter shows the raw
/// reading.
///
/// v5: `max_candidates` grew from 30 to 48. A single-syllable reading turns
/// its whole homophone set into candidates (24 for `wo`, 24 for `shi`), which
/// left no room for the words that follow in a 30-slot reply — the user saw
/// two thirds characters and one third words and reported the list as "不全"
/// on 2026-10-31. The display field moved with it, so the version has to
/// move too.
///
/// v6: `max_candidates` grew from 48 to 96 and the pipe buffer from 4096 to
/// 8192 bytes. A single-syllable reading now emits its *complete* homophone
/// set straight from the dictionary — `ke` has 93, `wo` has 64 — so the old
/// 48-slot cap cut the set in half and the user still saw an "incomplete
/// dictionary". The reply POD grew to ~6.6 KB, which no longer fits the old
/// 4 KB message-mode buffer.
///
/// v7: `max_candidates` grew from 96 to 512 and the pipe buffer from 8192 to
/// 65536 bytes. 96 was still a cap on a single syllable: `yi` has 461
/// characters in the dictionary, `ji` 376, `yu` 349. A one-syllable reading
/// must be able to show its whole set — the window pages through it 10 rows
/// at a time — so the reply has to be able to carry it. The reply POD is now
/// ~34 KB.
///
/// v8: `Reply` carries the half-typed tail of the reading (`tail_len` /
/// `tail`). While the user is still spelling the last syllable — `hewoz` on
/// the way to `hewozuo` — the engine answers for the readable prefix
/// (`hewo`) and reports the leftover (`z`), so the candidate box stays alive
/// mid-word instead of going blank. The adapter appends the tail when the
/// chosen candidate is committed: the candidates describe the prefix, and
/// nothing the user typed may be lost.
///
/// v9: `Reply` carries a per-candidate flag byte. The engine now completes
/// the half-typed syllable itself where it can — `hewoz` offers 和我在 /
/// 和我走 / 和我做, which are 和我 plus the missing syllable and therefore not
/// in the dictionary — so a commit must distinguish "this candidate already
/// contains those letters" from "put the tail back". Without the flag the
/// adapter appended `z` to 和我在 and produced 和我在z.
///
/// v10: `Reply` carries `syl_len`, the length of the reading's first
/// syllable. 逐音节选字 needs the split point and the adapter has no syllable
/// table: `hebi` splits at 2, so `+` can convert 和 first and 必 next.
///
/// v11: `syl_len` moved to the end of `Reply`, so the layout is now
/// **append-only**. A message-mode pipe fails the read outright when the
/// message is bigger than the reader's buffer, and that is what left every
/// already-running app without candidates after an engine update: the adapter
/// loaded in it is an older build with a smaller `Reply`. The engine now
/// answers each client with `replySizeFor(its version)` bytes, so an engine
/// update alone never breaks a running adapter again.
///
/// v12: `Reply` carries the built-in English/Japanese gloss for the first
/// `max_translated` candidates, plus a per-candidate flag byte that says
/// whether the candidate is a *user* word (Shift+digit may delete it) — and
/// the `forget` request that deletes one. Everything is appended after
/// `syl_len`, so a v11 adapter still reads exactly the bytes it knows.
///
/// v13: `Reply` carries the engine's 全角/半角 and 简中/繁体 state, so the
/// tray menu's six toggles reach the adapter through the reply it already
/// reads. Appended after the v12 glosses, so the layout stays append-only.
pub const version: u32 = 13;

/// Candidates that carry a translation. The window shows nine rows per page,
/// so a page never needs more; 64 covers several pages without letting the
/// reply grow past the pipe's 64 KB message buffer.
pub const max_translated: usize = 64;
/// Bytes of UTF-8 per gloss. Japanese runs ~3 bytes/char, so this is 16 chars
/// — enough for ありがとうございます and friends.
pub const max_gloss: usize = 48;
/// Bytes of the part-of-speech tag (`phr`, `adj`, …).
pub const max_pos: usize = 8;

/// `mode` value for 全角 (full width); anything else means 半角.
pub const width_full: u32 = 1;
/// `variant` value for 繁体 (zh-tw); anything else means 简体 (zh-cn).
pub const variant_trad: u32 = 1;

/// Bytes to write for a client speaking `v`.
///
/// Message-mode pipes deliver one message per read and *fail* the read when
/// the message is larger than the caller's buffer, so the engine must not
/// always send its own struct: an adapter built for v8 reads a 35032-byte
/// `Reply`, and sending it 35548 bytes made every conversion fail with
/// `ERROR_MORE_DATA` (reported 2026-11-01 as "现在候选不出词"). Every layout
/// after v8 only ever appended, so the older shapes are prefixes of the
/// current one.
pub fn replySizeFor(v: u32) usize {
    // v8: display + tail, no per-candidate flags.
    const v8 = @sizeOf(u32) * (6 + max_candidates) + max_candidates * max_text + 2 * max_reading;
    // v9 added the flag bytes; v10 put `syl_len` in front of them (a layout
    // that lasted one build), v11 moved it behind them.
    const v9 = v8 + max_candidates;
    const v11 = v9 + @sizeOf(u32);
    const v12 = v11 + max_candidates + max_translated * (2 * max_gloss + max_pos + 3);
    // v13 appended two state words after the v12 glosses.
    const v13 = v12 + 2 * @sizeOf(u32);
    if (v <= 8) return v8;
    if (v <= 10) return v9;
    if (v <= 11) return v11;
    if (v <= 12) return v12;
    return v13;
}

/// `\\.\pipe\MarinIMEEngine`. Local machine only: no `\\server` prefix.
pub const pipe_name: [*:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\pipe\\MarinIMEEngine");

/// Longest reading the adapter can hold (pinyin/romaji letters, plus the `'`
/// syllable separators the user types).
pub const max_reading: usize = 96;
/// Candidates returned per conversion. The window shows `page_rows` of them
/// at a time and `-` / `+` page through the rest. Sized so a single-syllable
/// reading fits its *whole* homophone set: the dictionary's largest is `yi`
/// with 461 characters, then `ji` 376 and `yu` 349. The multi-syllable DP
/// contributes at most `beam` (48) complete paths and the prefix pass at most
/// 32 completions, so 512 leaves room for both on top of a full homophone set.
pub const max_candidates: usize = 512;
/// Bytes of UTF-8 per candidate. CJK is 3 bytes/char, so this is 21 chars.
pub const max_text: usize = 64;

pub const Kind = enum(u32) {
    convert = 1,
    learn = 2,
    shutdown = 3,
    /// Adapter → engine: "this window is now in Chinese/English". The engine
    /// adopts it and redraws its tray icon, so the icon follows the focused
    /// window.
    set_mode = 4,
    /// Adapter → engine: "what is the 中/英 state?". Read-only: the engine
    /// never adopts a mode from this one, which is what keeps a background
    /// window's 250 ms poll from fighting the focused window.
    get_mode = 5,
    /// Adapter → engine: delete the user-dictionary entry `reading`+`choice`.
    /// Sent by Shift+digit on a candidate the engine flagged as a user word.
    /// The reply's `flags2[0]` bit `forgotten` says whether anything was
    /// removed, so the adapter can tell "deleted" from "it was not there".
    forget = 6,
};
pub const Lang = enum(u32) { zh = 0, en = 1, ja = 2 };

/// `mode` value for English input; anything else means Chinese.
pub const mode_english: u32 = 1;

pub const Request = extern struct {
    version: u32 = version,
    kind: u32 = @intFromEnum(Kind.convert),
    lang: u32 = @intFromEnum(Lang.zh),
    /// 中/英 state this adapter is reporting — `set_mode` only. 1 = English.
    mode: u32 = 0,
    reading_len: u32 = 0,
    reading: [max_reading]u8 = @splat(0),
    /// `learn` only: the text the user committed. Paired with `reading` (the
    /// pinyin it was typed as) this is what lets the engine raise exactly
    /// that pair next time — 常用词学习 needs both halves.
    choice_len: u32 = 0,
    choice: [max_text]u8 = @splat(0),

    /// Copy `s` in, truncating at `max_reading`. Truncation is safe: the
    /// adapter caps its own buffer at the same length, so it never triggers.
    pub fn setReading(self: *Request, s: []const u8) void {
        const n = @min(s.len, max_reading);
        @memcpy(self.reading[0..n], s[0..n]);
        self.reading_len = @intCast(n);
    }

    /// The reading as sent. Clamped defensively — the length arrives from
    /// another process.
    pub fn readingSlice(self: *const Request) []const u8 {
        const n = @min(@as(usize, self.reading_len), max_reading);
        return self.reading[0..n];
    }

    /// `learn` only: the committed candidate text. Clamped like the reading.
    pub fn setChoice(self: *Request, s: []const u8) void {
        const n = @min(s.len, max_text);
        @memcpy(self.choice[0..n], s[0..n]);
        self.choice_len = @intCast(n);
    }

    pub fn choiceSlice(self: *const Request) []const u8 {
        const n = @min(@as(usize, self.choice_len), max_text);
        return self.choice[0..n];
    }
};

pub const Reply = extern struct {
    count: u32 = 0,
    /// The engine's current 中/英 state (1 = English), stamped on every reply
    /// so any request doubles as a mode poll.
    mode: u32 = 0,
    /// Advances on every change of `mode` — a tray click or any window's
    /// `set_mode`. `click_seq` is the one that matters to an adapter: it moves
    /// only when the *user* clicked the tray icon, which is a global override
    /// every window follows. A plain Shift tap only moves `mode_seq`, so it
    /// changes the icon without dragging other windows along.
    mode_seq: u32 = 0,
    click_seq: u32 = 0,
    lens: [max_candidates]u32 = @splat(0),
    texts: [max_candidates * max_text]u8 = @splat(0),
    /// Length of `display`. 0 means "not provided" — English/Japanese
    /// readings, or an engine older than v4 — and the adapter falls back to
    /// showing the raw reading in the composition.
    display_len: u32 = 0,
    /// The reading split into syllables and joined by `'`, which is what the
    /// composition window shows while typing (`aw` displays as `a'w`). Only
    /// meaningful for Chinese readings; it never changes the candidates or
    /// what a commit inserts.
    display: [max_reading]u8 = @splat(0),
    /// Letters at the end of the reading that the engine could not read as a
    /// syllable yet — the user is still typing it (`hewoz` → `hewo` + `z`).
    /// The candidates then describe the readable prefix only, and the adapter
    /// appends this tail when one of them is committed. Empty in the normal
    /// case, and always empty when the whole reading parsed.
    tail_len: u32 = 0,
    tail: [max_reading]u8 = @splat(0),
    /// Per-candidate flags (see `tail_done`). A byte each rather than a
    /// bitfield: the engine writes slots in candidate order but reads them
    /// back through `tailDone`, and a plain array keeps that index-for-index.
    flags: [max_candidates]u8 = @splat(0),
    /// Length of the first syllable in `reading` (0 = nothing to split).
    /// Appended last on purpose: every field added from v10 on goes at the
    /// end, so an older adapter's layout stays a prefix of this one and
    /// `replySizeFor` can hand it exactly the bytes it understands.
    syl_len: u32 = 0,

    // ---- v12: user-word flag and built-in glosses -------------------------
    /// Second per-candidate flag byte (see `Flag`). A separate array rather
    /// than more bits in `flags`: that one is read at a fixed offset by v9 /
    /// v10 / v11 adapters, and widening it would move every byte after it.
    flags2: [max_candidates]u8 = @splat(0),
    en_lens: [max_translated]u8 = @splat(0),
    en: [max_translated * max_gloss]u8 = @splat(0),
    ja_lens: [max_translated]u8 = @splat(0),
    ja: [max_translated * max_gloss]u8 = @splat(0),
    pos_lens: [max_translated]u8 = @splat(0),
    pos: [max_translated * max_pos]u8 = @splat(0),

    // ---- v13: half/full width and 简/繁 state --------------------------
    /// The engine's current 全角/半角 state (1 = 全角). Stamped on every reply
    /// like `mode`, so the adapter learns it from any reply — including the
    /// `get_mode` poll it already sends — and applies it on commit.
    width: u32 = 0,
    /// The engine's current 简中/繁体 state (1 = 繁体 / zh-tw). Same
    /// propagation as `width`.
    variant: u32 = 0,

    /// The candidate is a user-dictionary entry, so Shift+digit may delete it.
    pub const user_word: u8 = 1;
    /// `forget` reply: the entry existed and was removed.
    pub const forgotten: u8 = 2;

    pub fn markUserWord(self: *Reply, index: usize) void {
        if (index >= max_candidates) return;
        self.flags2[index] |= user_word;
    }

    pub fn isUserWord(self: *const Reply, index: usize) bool {
        if (index >= max_candidates) return false;
        return (self.flags2[index] & user_word) != 0;
    }

    /// Store the English/Japanese gloss and part of speech for candidate
    /// `index`. Indices past `max_translated` are ignored — the window only
    /// ever shows a page at a time.
    pub fn setGloss(self: *Reply, index: usize, en: []const u8, ja: []const u8, pos: []const u8) void {
        if (index >= max_translated) return;
        storeGloss(&self.en_lens[index], self.en[index * max_gloss ..][0..max_gloss], en);
        storeGloss(&self.ja_lens[index], self.ja[index * max_gloss ..][0..max_gloss], ja);
        storeGloss(&self.pos_lens[index], self.pos[index * max_pos ..][0..max_pos], pos);
    }

    pub fn enGloss(self: *const Reply, index: usize) []const u8 {
        return self.gloss(self.en_lens[index], self.en[index * max_gloss ..][0..max_gloss]);
    }

    pub fn jaGloss(self: *const Reply, index: usize) []const u8 {
        return self.gloss(self.ja_lens[index], self.ja[index * max_gloss ..][0..max_gloss]);
    }

    pub fn posOf(self: *const Reply, index: usize) []const u8 {
        return self.gloss(self.pos_lens[index], self.pos[index * max_pos ..][0..max_pos]);
    }

    fn gloss(self: *const Reply, len: u8, src: []const u8) []const u8 {
        _ = self;
        const n = @min(@as(usize, len), src.len);
        return src[0..n];
    }

    /// The candidate already accounts for `tail`: it completed the syllable
    /// the user was still spelling, so its text contains those letters and a
    /// commit must not append them again.
    pub const tail_done: u8 = 1;

    /// Bytes of the reading covered by its first syllable, or 0 when the
    /// reading is a single syllable and there is nothing to convert step by
    /// step. The adapter uses it for 逐音节选字: `hebi` splits at 2, so it can
    /// convert 和 first, then 必.
    pub fn setSylLen(self: *Reply, n: usize) void {
        self.syl_len = @intCast(@min(n, max_reading));
    }

    pub fn sylLen(self: *const Reply) usize {
        return @min(@as(usize, self.syl_len), max_reading);
    }

    pub fn markTailDone(self: *Reply, index: usize) void {
        if (index >= max_candidates) return;
        self.flags[index] |= tail_done;
    }

    pub fn tailDone(self: *const Reply, index: usize) bool {
        if (index >= max_candidates) return false;
        return (self.flags[index] & tail_done) != 0;
    }

    /// Store candidate `index`. `count` tracks the highest slot written, so
    /// the engine can fill slots in order and ignore the rest.
    pub fn set(self: *Reply, index: usize, value: []const u8) void {
        if (index >= max_candidates) return;
        const base = index * max_text;
        const n = @min(value.len, max_text);
        @memcpy(self.texts[base .. base + n], value[0..n]);
        self.lens[index] = @intCast(n);
        if (index + 1 > self.count) self.count = @intCast(index + 1);
    }

    /// Candidate `index`, clamped to what was actually written.
    pub fn text(self: *const Reply, index: usize) []const u8 {
        if (index >= max_candidates) return "";
        const base = index * max_text;
        const n = @min(@as(usize, self.lens[index]), max_text);
        return self.texts[base .. base + n];
    }

    /// Store the composition display form. Clamped like everything else that
    /// crosses the pipe.
    pub fn setDisplay(self: *Reply, s: []const u8) void {
        const n = @min(s.len, max_reading);
        @memcpy(self.display[0..n], s[0..n]);
        self.display_len = @intCast(n);
    }

    /// The display form as sent, clamped to what was actually written.
    pub fn displaySlice(self: *const Reply) []const u8 {
        const n = @min(@as(usize, self.display_len), max_reading);
        return self.display[0..n];
    }

    /// Store the half-typed tail (see `tail_len`). Clamped like the display.
    pub fn setTail(self: *Reply, s: []const u8) void {
        const n = @min(s.len, max_reading);
        @memcpy(self.tail[0..n], s[0..n]);
        self.tail_len = @intCast(n);
    }

    pub fn tailSlice(self: *const Reply) []const u8 {
        const n = @min(@as(usize, self.tail_len), max_reading);
        return self.tail[0..n];
    }
};

// ---------------------------------------------------------------------------
// Tests (pure — no pipe, no Win32)
// ---------------------------------------------------------------------------

/// Copy `src` into a fixed gloss slot, recording the byte count. Module-level
/// so `setGloss` stays a method with no borrow juggling.
fn storeGloss(len: *u8, dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    len.* = @intCast(n);
}

test "setReading copies and reports the length" {
    var req = Request{};
    req.setReading("nihao");
    try std.testing.expectEqual(@as(u32, 5), req.reading_len);
    try std.testing.expectEqualStrings("nihao", req.readingSlice());
}

test "setReading truncates instead of overflowing" {
    var req = Request{};
    var long: [max_reading + 40]u8 = undefined;
    @memset(&long, 'a');
    req.setReading(&long);
    try std.testing.expectEqual(@as(u32, max_reading), req.reading_len);
    try std.testing.expectEqual(max_reading, req.readingSlice().len);
}

test "readingSlice clamps a hostile length from the peer" {
    var req = Request{};
    req.setReading("ab");
    req.reading_len = 0xFFFF_FFFF; // as if a broken peer wrote it
    try std.testing.expectEqual(max_reading, req.readingSlice().len);
}

test "Reply stores candidates and tracks count" {
    var rep = Reply{};
    rep.set(0, "你好");
    rep.set(1, "尼好");
    try std.testing.expectEqual(@as(u32, 2), rep.count);
    try std.testing.expectEqualStrings("你好", rep.text(0));
    try std.testing.expectEqualStrings("尼好", rep.text(1));
    // Never written: empty, not garbage.
    try std.testing.expectEqualStrings("", rep.text(2));
    try std.testing.expectEqualStrings("", rep.text(99));
}

test "Reply truncates an over-long candidate" {
    var rep = Reply{};
    var long: [max_text + 10]u8 = undefined;
    @memset(&long, 'x');
    rep.set(3, &long);
    try std.testing.expectEqual(max_text, rep.text(3).len);
    // Slots 0..2 were never written, so count stays at 4 only because slot 3
    // was the highest written — the engine fills in order.
    try std.testing.expectEqual(@as(u32, 4), rep.count);
}

test "replySizeFor matches what each version's adapter reads" {
    // The current build gets the whole struct.
    try std.testing.expectEqual(@sizeOf(Reply), replySizeFor(version));
    // v8 knew the reply up to `tail`: everything after it (flags, syl_len) was
    // added later, so that is exactly its size.
    try std.testing.expectEqual(@sizeOf(u32) * (6 + max_candidates) + max_candidates * max_text + 2 * max_reading, replySizeFor(8));
    // Strictly growing, and every older shape is a prefix of the current one —
    // that is what makes truncating safe.
    try std.testing.expect(replySizeFor(8) < replySizeFor(9));
    try std.testing.expect(replySizeFor(9) < replySizeFor(11));
    try std.testing.expect(replySizeFor(11) < replySizeFor(12));
    try std.testing.expect(replySizeFor(12) < @sizeOf(Reply));
    try std.testing.expect(replySizeFor(version) == @sizeOf(Reply));
}

test "Reply.set ignores out-of-range slots" {
    var rep = Reply{};
    rep.set(max_candidates, "ignored");
    try std.testing.expectEqual(@as(u32, 0), rep.count);
}

test "both messages are fixed-size PODs" {
    // Message-mode pipes deliver one write as one read, so a struct that is
    // not plain-old-data would break framing.
    try std.testing.expectEqual(@sizeOf(u32) * 6 + max_reading + max_text, @sizeOf(Request));
    // 7 u32 scalars + the per-candidate lens, the text blob, then the two
    // reading-sized buffers: `display` and the half-typed `tail` (v8), plus
    // one flag byte per candidate (v9) and the v12 gloss block.
    const base = @sizeOf(u32) * (7 + max_candidates) + max_candidates * max_text + 2 * max_reading + max_candidates;
    const gloss = max_candidates + max_translated * (2 * max_gloss + max_pos + 3);
    // v13 appended the two state words (width, variant).
    const state = 2 * @sizeOf(u32);
    try std.testing.expectEqual(base + gloss + state, @sizeOf(Reply));
    // Must fit the pipe's message buffer (pipe.zig: 65536).
    try std.testing.expect(@sizeOf(Request) < 65536);
    try std.testing.expect(@sizeOf(Reply) < 65536);
}

test "glosses round-trip and clamp" {
    var rep = Reply{};
    rep.setGloss(0, "i love you", "愛してる", "phr");
    try std.testing.expectEqualStrings("i love you", rep.enGloss(0));
    try std.testing.expectEqualStrings("愛してる", rep.jaGloss(0));
    try std.testing.expectEqualStrings("phr", rep.posOf(0));
    // Untouched slots read empty, not garbage.
    try std.testing.expectEqualStrings("", rep.enGloss(1));
    // Out of range is a no-op, not a crash.
    rep.setGloss(max_translated + 5, "x", "y", "z");
    // A gloss longer than the slot is truncated, never overflowed.
    var long: [max_gloss + 20]u8 = undefined;
    @memset(&long, 'a');
    rep.setGloss(2, &long, &long, "n");
    try std.testing.expectEqual(max_gloss, rep.enGloss(2).len);
}

test "user_word flag is per candidate" {
    var rep = Reply{};
    rep.markUserWord(3);
    try std.testing.expect(rep.isUserWord(3));
    try std.testing.expect(!rep.isUserWord(2));
    try std.testing.expect(!rep.isUserWord(max_candidates + 1));
}

test "Reply carries the composition display form" {
    var rep = Reply{};
    // Never written: empty, which the adapter reads as "show the raw reading".
    try std.testing.expectEqualStrings("", rep.displaySlice());
    rep.setDisplay("a'w");
    try std.testing.expectEqualStrings("a'w", rep.displaySlice());
    var long: [max_reading + 20]u8 = undefined;
    @memset(&long, 'x');
    rep.setDisplay(&long);
    try std.testing.expectEqual(max_reading, rep.displaySlice().len);
    // A hostile length from a broken peer is clamped, not trusted.
    rep.display_len = 0xFFFF_FFFF;
    try std.testing.expectEqual(max_reading, rep.displaySlice().len);
}

test "setTail copies and clamps like the display" {
    var rep = Reply{};
    // Nothing trimmed: the default carries no tail.
    try std.testing.expectEqual(@as(usize, 0), rep.tailSlice().len);
    rep.setTail("z");
    try std.testing.expectEqual(@as(u32, 1), rep.tail_len);
    try std.testing.expectEqualStrings("z", rep.tailSlice());
    // A hostile length from a broken peer is clamped, not trusted.
    rep.tail_len = 0xFFFF_FFFF;
    try std.testing.expectEqual(max_reading, rep.tailSlice().len);
}

test "setChoice copies and clamps like the reading" {
    var req = Request{};
    req.setChoice("你好");
    try std.testing.expectEqualStrings("你好", req.choiceSlice());
    req.setChoice("");
    try std.testing.expectEqualStrings("", req.choiceSlice());
    var long: [max_text + 20]u8 = undefined;
    @memset(&long, 'x');
    req.setChoice(&long);
    try std.testing.expectEqual(max_text, req.choiceSlice().len);
    // A hostile length from a broken peer is clamped, not trusted.
    req.choice_len = 0xFFFF_FFFF;
    try std.testing.expectEqual(max_text, req.choiceSlice().len);
}
