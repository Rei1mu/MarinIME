//! 上屏文本的两种字形变换：全角/半角与简体→繁体。
//!
//! 两者都只在**提交给文档的那一刻**发生，不改候选、不改字典、不改阅读缓冲：
//! 字典和候选一律是简体，用户打出来的读音也不因字形开关而变。变换是纯文本
//! 变换，无状态，所以能单独测试，不需要 Win32 或 TSF。
//!
//! 全角/半角按 Unicode 的半角/全角形式区段逐字符换算：
//!   * 全角：ASCII 可打印字符 → 全角码点（U+FF01..U+FF5E），空格 → U+3000；
//!     已经是全角的字符原样保留。
//!   * 半角：全角字母数字 → 其 ASCII 原型，U+3000 → 普通空格。
//! 中文标点（，。！？；：）本就是全角，不在映射区段内，两个方向都不动它。

const std = @import("std");
const trad = @import("dict/trad_s2t.zig");

/// 全角形式起点：`！`（U+FF01），与半角 `!`（U+0021）相差 0xFEE0。
const full_base: u21 = 0xFF01;
/// 全角字母数字区段终点：`～`（U+FF5E），即 `~`（U+007E）的全角。
const full_end: u21 = 0xFF5E;
/// 表意空格（全角空格）U+3000。
const ideographic_space: u21 = 0x3000;

/// 把 `s` 按当前字形状态写进 `out`，返回写入的字节数。
///
/// `out` 至少要有 `s.len * 3` 的空间：全角会把一个 ASCII 字符扩成三字节，
/// UTF-8 的最长编码即 3 字节/码点。`full` 为真时半角 ASCII → 全角；为假时
/// 全角字母数字 → 半角。`trad_` 为真时逐字查简繁表。两者可同时为真。
pub fn apply(s: []const u8, out: []u8, full: bool, trad_: bool) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) {
        const cp = std.unicode.utf8Decode(s[i..]) catch break;
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;

        var c = cp;
        if (trad_) {
            if (lookup(cp)) |tc| c = tc;
        }
        if (full) {
            c = if (c == ' ') ideographic_space else if (c >= 0x21 and c <= 0x7E) c + 0xFEE0 else c;
        } else if (c >= full_base and c <= full_end) {
            c -= 0xFEE0;
        } else if (c == ideographic_space) {
            c = ' ';
        }

        n += std.unicode.utf8Encode(c, out[n..]) catch break;
    }
    return out[0..n];
}

/// 简繁表中 `cp` 的繁体字形，查不到返回 null。
///
/// 线性扫 `s2t`：只有 4012 个键，上屏文本每个字一次查询，在缓存里线性扫
/// 比建哈希表更快，也省掉一次启动分配。
fn lookup(cp: u21) ?u21 {
    for (trad.s2t) |pair| {
        const key = std.unicode.utf8Decode(pair[0]) catch continue;
        if (key == cp) return std.unicode.utf8Decode(pair[1]) catch continue;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests (pure — no Win32, no TSF)
// ---------------------------------------------------------------------------

test "全角：ASCII 标点与字母数字转全角，中文不动" {
    var out: [128]u8 = undefined;
    const got = apply("a1!z- ", &out, true, false);
    try std.testing.expectEqualStrings("ａ１！ｚ－　", got);
    try std.testing.expectEqualStrings("你好", apply("你好", &out, true, false));
    // 已经是全角的字符保持不变。
    try std.testing.expectEqualStrings("Ａ１", apply("Ａ１", &out, true, false));
}

test "半角：全角转回 ASCII，表意空格转普通空格，中文不动" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("A1! z", apply("Ａ１！　ｚ", &out, false, false));
    try std.testing.expectEqualStrings("你好", apply("你好", &out, false, false));
    // 已经是半角的字符保持不变。
    try std.testing.expectEqualStrings("A1", apply("A1", &out, false, false));
}

test "全角与半角互逆" {
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    const full = apply("Hello, World! 123", &a, true, false);
    try std.testing.expectEqualStrings("Hello, World! 123", apply(full, &b, false, false));
}

test "简体转繁体：逐字查表" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("中國語文學習", apply("中国语文学习", &out, false, true));
}

test "简体转繁体：查不到的字原样保留" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("你好A1", apply("你好A1", &out, false, true));
}

test "繁简与全角可同时生效" {
    var out: [128]u8 = undefined;
    // 简体字转繁体，其中的 ASCII 同时转全角。
    try std.testing.expectEqualStrings("中國ＡＢ", apply("中国AB", &out, true, true));
}
