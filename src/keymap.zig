//! Key classification, shared by the TSF adapter and the engine.
//!
//! The adapter runs this in `OnTestKeyDown` to answer "will you consume this
//! key?" without a round trip, and the engine runs it again in `OnKeyDown`
//! to decide what to do. Both must agree, so the rule lives in exactly one
//! place.

const std = @import("std");

pub const VK_BACK: u16 = 0x08;
pub const VK_TAB: u16 = 0x09;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_ESCAPE: u16 = 0x1B;
pub const VK_SPACE: u16 = 0x20;
pub const VK_UP: u16 = 0x26;
pub const VK_DOWN: u16 = 0x28;
/// PgUp / PgDn — the always-available page keys. `+` is spent on 逐音节选字
/// while a multi-syllable reading is open, so paging needs a key that never
/// changes meaning.
pub const VK_PRIOR: u16 = 0x21;
pub const VK_NEXT: u16 = 0x22;
pub const VK_0: u16 = 0x30;
pub const VK_1: u16 = 0x31;
pub const VK_9: u16 = 0x39;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_A: u16 = 0x41;
pub const VK_Z: u16 = 0x5A;
/// `'` — the pinyin syllable separator (xi'an → 西安 rather than trying to
/// match "xian" as one syllable).
pub const VK_OEM_7: u16 = 0xDE;
/// `-_` and `=+`: page the candidate list. Both are consumed while a reading
/// is open, because a reading never contains either character anyway.
pub const VK_OEM_MINUS: u16 = 0xBD;
pub const VK_OEM_PLUS: u16 = 0xBB;
/// `,` and `.` — the adapter turns these into `，` / `。` while in Chinese
/// mode, the way every Chinese IME does.
pub const VK_OEM_COMMA: u16 = 0xBC;
pub const VK_OEM_PERIOD: u16 = 0xBE;

pub const Action = enum { letter, backspace, escape, commit, digit, up, down, toggle, separator, page_up, page_down, punct_comma, punct_period, gloss_primary, gloss_secondary, forget, cycle_gloss, pass };

/// What the IME does with a key-down.
///
/// `has_reading` is true while a composition is open. The adapter passes a
/// proxy (0 or 1) because it does not track the buffer; that is enough to
/// reproduce every decision, since all non-letter actions depend only on
/// "is a reading open".
///
/// `ctrl` short-circuits everything else: a Ctrl combo belongs to the
/// application (Ctrl+C, Ctrl+V, Ctrl+A, Ctrl+Z), never to the reading. Without
/// this a Ctrl+C during a composition was classified as a plain letter and
/// typed `c` into the document instead of copying — reported 2026-10-31.
/// Ctrl+Space is the one exception and is decided by the caller before it gets
/// here. Ctrl+digit is the second: it commits the *gloss* of a candidate
/// (see `gloss_primary`), and only while a candidate list is on screen. A bare
/// Ctrl is the third: it cycles the candidate window's gloss line
/// (原文 → 英文 → 日文 → 原文).
///
/// The digit modifiers are all about the translation feature:
///   * Ctrl+1..9  — commit the primary gloss (English, or Japanese when the
///     settings put Japanese first);
///   * Alt+1..9   — commit the other gloss;
///   * Shift+1..9 — delete that candidate from the user dictionary, or report
///     that it is not a remembered word.
pub fn keyAction(vk: u16, shift: bool, ctrl: bool, alt: bool, has_reading: bool, has_candidates: bool) Action {
    // Digit combos only mean something while a candidate list is showing;
    // otherwise the application keeps its shortcuts.
    if (has_reading and has_candidates and vk >= VK_1 and vk <= VK_9) {
        if (ctrl) return .gloss_primary;
        if (alt) return .gloss_secondary;
        if (shift) return .forget;
    }
    // Bare Ctrl cycles which text the gloss line shows (原文 → 英文 → 日文 →
    // 原文) while a reading is open. A Ctrl held with a digit is the gloss
    // commit below, and any other Ctrl combo belongs to the application.
    if (has_reading and vk == VK_CONTROL and ctrl and !alt and !shift) return .cycle_gloss;
    if (ctrl or alt) return .pass;
    if (vk >= VK_A and vk <= VK_Z) {
        // Shift+letter is plain uppercase typing, not a reading.
        return if (shift) .pass else .letter;
    }
    if (!has_reading) return .pass;
    return switch (vk) {
        VK_BACK => .backspace,
        VK_ESCAPE => .escape,
        VK_RETURN, VK_SPACE, VK_TAB => .commit,
        VK_UP => .up,
        VK_DOWN => .down,
        VK_1...VK_9 => if (has_candidates) .digit else .pass,
        // Syllable separator: xi'an is 西安, xian is 先 — the apostrophe is
        // the difference, so it belongs in the reading while composing.
        VK_OEM_7 => .separator,
        VK_OEM_MINUS, VK_PRIOR => .page_up,
        VK_OEM_PLUS, VK_NEXT => .page_down,
        else => .pass,
    };
}

test "letters start a reading unless Shift is held" {
    try std.testing.expectEqual(Action.letter, keyAction('A', false, false, false, false, false));
    try std.testing.expectEqual(Action.letter, keyAction('Z', false, false, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction('A', true, false, false, false, false));
}

test "ctrl combos always reach the application" {
    // Ctrl+C must copy, not type `c` into the document — reported 2026-10-31.
    try std.testing.expectEqual(Action.pass, keyAction('C', false, true, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction('V', false, true, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction('A', false, true, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction('Z', false, true, false, true, true));
    // With no reading open it would pass anyway; the modifier alone decides.
    try std.testing.expectEqual(Action.pass, keyAction('C', false, true, false, false, false));
    // Ctrl+Shift+letter too.
    try std.testing.expectEqual(Action.pass, keyAction('C', true, true, false, true, true));
}

test "editing keys only act while a reading is open" {
    try std.testing.expectEqual(Action.pass, keyAction(VK_BACK, false, false, false, false, false));
    try std.testing.expectEqual(Action.backspace, keyAction(VK_BACK, false, false, false, true, false));
    try std.testing.expectEqual(Action.escape, keyAction(VK_ESCAPE, false, false, false, true, false));
    try std.testing.expectEqual(Action.commit, keyAction(VK_SPACE, false, false, false, true, true));
    try std.testing.expectEqual(Action.commit, keyAction(VK_RETURN, false, false, false, true, true));
}

test "digits pick a candidate only when one exists" {
    try std.testing.expectEqual(Action.digit, keyAction(VK_1, false, false, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction(VK_1, false, false, false, true, false));
    try std.testing.expectEqual(Action.pass, keyAction(VK_0, false, false, false, true, true));
}

test "arrows navigate only while a reading is open" {
    try std.testing.expectEqual(Action.up, keyAction(VK_UP, false, false, false, true, true));
    try std.testing.expectEqual(Action.down, keyAction(VK_DOWN, false, false, false, true, true));
    try std.testing.expectEqual(Action.pass, keyAction(VK_UP, false, false, false, false, false));
}

test "the apostrophe separates syllables only while composing" {
    try std.testing.expectEqual(Action.separator, keyAction(VK_OEM_7, false, false, false, true, false));
    try std.testing.expectEqual(Action.separator, keyAction(VK_OEM_7, false, false, false, true, true));
    // With no reading open it must reach the host: that is how you type
    // "don't" into a document.
    try std.testing.expectEqual(Action.pass, keyAction(VK_OEM_7, false, false, false, false, false));
}

test "minus and plus page the candidate list while composing" {
    try std.testing.expectEqual(Action.page_up, keyAction(VK_OEM_MINUS, false, false, false, true, true));
    try std.testing.expectEqual(Action.page_down, keyAction(VK_OEM_PLUS, false, false, false, true, true));
    // PgUp / PgDn page too: `+` is spent on 逐音节选字 for multi-syllable
    // readings, so a page key that never changes meaning has to exist.
    try std.testing.expectEqual(Action.page_up, keyAction(VK_PRIOR, false, false, false, true, true));
    try std.testing.expectEqual(Action.page_down, keyAction(VK_NEXT, false, false, false, true, true));
    // Shift+= is '+' on a US keyboard; the page keys ignore Shift so the
    // hotkey works without holding it.
    try std.testing.expectEqual(Action.page_down, keyAction(VK_OEM_PLUS, true, false, false, true, true));
    // Not composing: the characters belong to the document.
    try std.testing.expectEqual(Action.pass, keyAction(VK_OEM_MINUS, false, false, false, false, false));
    try std.testing.expectEqual(Action.pass, keyAction(VK_OEM_PLUS, false, false, false, false, false));
}
