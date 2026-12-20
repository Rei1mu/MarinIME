//! 日本語入力（P2）：ローマ字 / 直接かなの二モード + 仮名→漢字変換。
//!
//! 入力検出：バイトが全て ASCII（< 0x80）ならローマ字モード、さもなければ
//! 直接かなモード（ひらがな UTF-8 をそのまま読みとして扱う）。
//!
//! パイプライン：
//!   1. ローマ字 → かな（greedy longest-match、二重「nn」→ ん、
//!      二重子音「kk」「tt」等 → っ を特別扱い、gakkou → がっこう）。
//!   2. かな文字列上を Viterbi（chinese.zig と同じ DP）で切分。辞書は
//!      「整語かな→漢字（高スコア）」と「単かな→自身（低スコア、兜底直送）」を併記。
//!   3. 全セグメントが直送かななら .direct、さもなければ .word / .sentence。
//!
//! 候補の `text` は State の arena で組み立てる。各 convert で arena をリセットするため、
//! 呼び出し側は次の convert までに前のリストを消費・解放しなければならない。

const std = @import("std");
const conv = @import("../converter.zig");
const Converter = conv.Converter;
const Candidate = conv.Candidate;
const CandidateKind = Candidate.Kind;
const Allocator = std.mem.Allocator;

/// ローマ字 → かなの対応表。greedy longest-match するため長い羅字を前に並べる。
const RomajiEntry = struct {
    romaji: []const u8,
    kana: []const u8,
};

const romaji_kana = [_]RomajiEntry{
    // 3 文字（拗音・長音）
    .{ .romaji = "kya", .kana = "きゃ" },
    .{ .romaji = "kyu", .kana = "きゅ" },
    .{ .romaji = "kyo", .kana = "きょ" },
    .{ .romaji = "sha", .kana = "しゃ" },
    .{ .romaji = "shu", .kana = "しゅ" },
    .{ .romaji = "sho", .kana = "しょ" },
    .{ .romaji = "cha", .kana = "ちゃ" },
    .{ .romaji = "chu", .kana = "ちゅ" },
    .{ .romaji = "cho", .kana = "ちょ" },
    .{ .romaji = "gya", .kana = "ぎゃ" },
    .{ .romaji = "gyu", .kana = "ぎゅ" },
    .{ .romaji = "gyo", .kana = "ぎょ" },
    .{ .romaji = "zya", .kana = "じゃ" },
    .{ .romaji = "zyu", .kana = "じゅ" },
    .{ .romaji = "zyo", .kana = "じょ" },
    .{ .romaji = "nya", .kana = "にゃ" },
    .{ .romaji = "nyu", .kana = "にゅ" },
    .{ .romaji = "nyo", .kana = "にょ" },
    .{ .romaji = "mya", .kana = "みゃ" },
    .{ .romaji = "myu", .kana = "みゅ" },
    .{ .romaji = "myo", .kana = "みょ" },
    .{ .romaji = "rya", .kana = "りゃ" },
    .{ .romaji = "ryu", .kana = "りゅ" },
    .{ .romaji = "ryo", .kana = "りょ" },
    .{ .romaji = "lya", .kana = "りゃ" },
    .{ .romaji = "lyu", .kana = "りゅ" },
    .{ .romaji = "lyo", .kana = "りょ" },
    .{ .romaji = "sya", .kana = "しゃ" },
    .{ .romaji = "syu", .kana = "しゅ" },
    .{ .romaji = "syo", .kana = "しょ" },
    .{ .romaji = "tya", .kana = "ちゃ" },
    .{ .romaji = "tyu", .kana = "ちゅ" },
    .{ .romaji = "tyo", .kana = "ちょ" },
    // 2 文字（基本五十音 + ダクテン/ハクテン）
    .{ .romaji = "ka", .kana = "か" },
    .{ .romaji = "ki", .kana = "き" },
    .{ .romaji = "ku", .kana = "く" },
    .{ .romaji = "ke", .kana = "け" },
    .{ .romaji = "ko", .kana = "こ" },
    .{ .romaji = "sa", .kana = "さ" },
    .{ .romaji = "shi", .kana = "し" },
    .{ .romaji = "si", .kana = "し" },
    .{ .romaji = "su", .kana = "す" },
    .{ .romaji = "se", .kana = "せ" },
    .{ .romaji = "so", .kana = "そ" },
    .{ .romaji = "ta", .kana = "た" },
    .{ .romaji = "chi", .kana = "ち" },
    .{ .romaji = "ti", .kana = "ち" },
    .{ .romaji = "tsu", .kana = "つ" },
    .{ .romaji = "tu", .kana = "つ" },
    .{ .romaji = "te", .kana = "て" },
    .{ .romaji = "to", .kana = "と" },
    .{ .romaji = "na", .kana = "な" },
    .{ .romaji = "ni", .kana = "に" },
    .{ .romaji = "nu", .kana = "ぬ" },
    .{ .romaji = "ne", .kana = "ね" },
    .{ .romaji = "no", .kana = "の" },
    .{ .romaji = "ha", .kana = "は" },
    .{ .romaji = "hi", .kana = "ひ" },
    .{ .romaji = "fu", .kana = "ふ" },
    .{ .romaji = "hu", .kana = "ふ" },
    .{ .romaji = "he", .kana = "へ" },
    .{ .romaji = "ho", .kana = "ほ" },
    .{ .romaji = "ma", .kana = "ま" },
    .{ .romaji = "mi", .kana = "み" },
    .{ .romaji = "mu", .kana = "む" },
    .{ .romaji = "me", .kana = "め" },
    .{ .romaji = "mo", .kana = "も" },
    .{ .romaji = "ya", .kana = "や" },
    .{ .romaji = "yu", .kana = "ゆ" },
    .{ .romaji = "yo", .kana = "よ" },
    .{ .romaji = "ra", .kana = "ら" },
    .{ .romaji = "ri", .kana = "り" },
    .{ .romaji = "ru", .kana = "る" },
    .{ .romaji = "re", .kana = "れ" },
    .{ .romaji = "ro", .kana = "ろ" },
    // NOTE: "wa" is handled contextually in romajiToKana (は vs わ) and is
    // deliberately not listed here; "wo" (を) stays in the table.
    .{ .romaji = "wo", .kana = "を" },
    .{ .romaji = "ga", .kana = "が" },
    .{ .romaji = "gi", .kana = "ぎ" },
    .{ .romaji = "gu", .kana = "ぐ" },
    .{ .romaji = "ge", .kana = "げ" },
    .{ .romaji = "go", .kana = "ご" },
    .{ .romaji = "za", .kana = "ざ" },
    .{ .romaji = "ji", .kana = "じ" },
    .{ .romaji = "zi", .kana = "じ" },
    .{ .romaji = "zu", .kana = "ず" },
    .{ .romaji = "ze", .kana = "ぜ" },
    .{ .romaji = "zo", .kana = "ぞ" },
    .{ .romaji = "da", .kana = "だ" },
    .{ .romaji = "di", .kana = "じ" },
    .{ .romaji = "du", .kana = "ず" },
    .{ .romaji = "de", .kana = "で" },
    .{ .romaji = "do", .kana = "ど" },
    .{ .romaji = "ba", .kana = "ば" },
    .{ .romaji = "bi", .kana = "び" },
    .{ .romaji = "bu", .kana = "ぶ" },
    .{ .romaji = "be", .kana = "べ" },
    .{ .romaji = "bo", .kana = "ぼ" },
    .{ .romaji = "pa", .kana = "ぱ" },
    .{ .romaji = "pi", .kana = "ぴ" },
    .{ .romaji = "pu", .kana = "ぷ" },
    .{ .romaji = "pe", .kana = "ぺ" },
    .{ .romaji = "po", .kana = "ぽ" },
    .{ .romaji = "la", .kana = "ら" },
    .{ .romaji = "li", .kana = "り" },
    .{ .romaji = "lu", .kana = "る" },
    .{ .romaji = "le", .kana = "れ" },
    .{ .romaji = "lo", .kana = "ろ" },
    // 1 文字
    .{ .romaji = "a", .kana = "あ" },
    .{ .romaji = "i", .kana = "い" },
    .{ .romaji = "u", .kana = "う" },
    .{ .romaji = "e", .kana = "え" },
    .{ .romaji = "o", .kana = "お" },
    .{ .romaji = "n", .kana = "ん" },
};

/// Viterbi の辞書エントリ。`kana` は読み（仮名）、`text` は出力（漢字または仮名）。
const Seg = struct {
    kana: []const u8,
    text: []const u8,
    score: f32,
    direct: bool, // true なら兜底直送（単かな→自身）
};

pub const State = struct {
    segments: []const Seg,
    arena: std.heap.ArenaAllocator,
};

// 辞書：整語かな→漢字（高スコア、direct=false）+ 単かな→自身（低スコア、direct=true）。
const source_segments = [_]Seg{
    // ---- 整語（漢字、高スコア） ----
    .{ .kana = "にほん", .text = "日本", .score = 100, .direct = false },
    .{ .kana = "せかい", .text = "世界", .score = 85, .direct = false },
    .{ .kana = "じんるい", .text = "人類", .score = 80, .direct = false },
    .{ .kana = "わたし", .text = "私", .score = 95, .direct = false },
    .{ .kana = "ともだち", .text = "友達", .score = 90, .direct = false },
    .{ .kana = "せんせい", .text = "先生", .score = 90, .direct = false },
    .{ .kana = "ひと", .text = "人", .score = 85, .direct = false },
    .{ .kana = "はなし", .text = "話", .score = 85, .direct = false },
    .{ .kana = "ことば", .text = "言葉", .score = 85, .direct = false },
    .{ .kana = "さくら", .text = "桜", .score = 85, .direct = false },
    .{ .kana = "がっこう", .text = "学校", .score = 85, .direct = false },
    .{ .kana = "しごと", .text = "仕事", .score = 85, .direct = false },
    .{ .kana = "けんきゅう", .text = "研究", .score = 85, .direct = false },
    .{ .kana = "かいしゃ", .text = "会社", .score = 85, .direct = false },
    .{ .kana = "だいがく", .text = "大学", .score = 85, .direct = false },
    .{ .kana = "うみ", .text = "海", .score = 80, .direct = false },
    .{ .kana = "はな", .text = "花", .score = 80, .direct = false },
    .{ .kana = "やま", .text = "山", .score = 80, .direct = false },
    .{ .kana = "そら", .text = "空", .score = 80, .direct = false },
    .{ .kana = "ひかり", .text = "光", .score = 80, .direct = false },
    .{ .kana = "たべもの", .text = "食べ物", .score = 80, .direct = false },
    .{ .kana = "のみもの", .text = "飲み物", .score = 80, .direct = false },
    .{ .kana = "えいが", .text = "映画", .score = 80, .direct = false },
    .{ .kana = "ゆめ", .text = "夢", .score = 80, .direct = false },
    .{ .kana = "いのち", .text = "命", .score = 80, .direct = false },
    .{ .kana = "うた", .text = "歌", .score = 80, .direct = false },
    .{ .kana = "れんしゅう", .text = "練習", .score = 80, .direct = false },
    .{ .kana = "けんこう", .text = "健康", .score = 80, .direct = false },
    .{ .kana = "ぎじゅつ", .text = "技術", .score = 80, .direct = false },
    .{ .kana = "ほん", .text = "本", .score = 80, .direct = false },
    .{ .kana = "ねこ", .text = "猫", .score = 80, .direct = false },
    .{ .kana = "いぬ", .text = "犬", .score = 80, .direct = false },
    .{ .kana = "つき", .text = "月", .score = 80, .direct = false },
    .{ .kana = "たいよう", .text = "太陽", .score = 80, .direct = false },
    .{ .kana = "ちきゅう", .text = "地球", .score = 80, .direct = false },
    .{ .kana = "あき", .text = "秋", .score = 75, .direct = false },
    .{ .kana = "こい", .text = "恋", .score = 75, .direct = false },
    .{ .kana = "たんご", .text = "単語", .score = 75, .direct = false },
    .{ .kana = "おんがく", .text = "音楽", .score = 75, .direct = false },
    .{ .kana = "すうがく", .text = "数学", .score = 75, .direct = false },
    .{ .kana = "みず", .text = "水", .score = 75, .direct = false },
    .{ .kana = "ほし", .text = "星", .score = 75, .direct = false },
    .{ .kana = "きせつ", .text = "季節", .score = 75, .direct = false },
    .{ .kana = "はる", .text = "春", .score = 70, .direct = false },
    .{ .kana = "なつ", .text = "夏", .score = 70, .direct = false },
    .{ .kana = "ふゆ", .text = "冬", .score = 70, .direct = false },
    .{ .kana = "あめ", .text = "雨", .score = 70, .direct = false },
    .{ .kana = "かぜ", .text = "風", .score = 70, .direct = false },
    .{ .kana = "き", .text = "木", .score = 70, .direct = false },
    .{ .kana = "ひ", .text = "日", .score = 75, .direct = false },
    // ---- 単かな（兜底直送、低スコア） ----
    .{ .kana = "あ", .text = "あ", .score = 1, .direct = true },
    .{ .kana = "い", .text = "い", .score = 1, .direct = true },
    .{ .kana = "う", .text = "う", .score = 1, .direct = true },
    .{ .kana = "え", .text = "え", .score = 1, .direct = true },
    .{ .kana = "お", .text = "お", .score = 1, .direct = true },
    .{ .kana = "か", .text = "か", .score = 1, .direct = true },
    .{ .kana = "き", .text = "き", .score = 1, .direct = true },
    .{ .kana = "く", .text = "く", .score = 1, .direct = true },
    .{ .kana = "け", .text = "け", .score = 1, .direct = true },
    .{ .kana = "こ", .text = "こ", .score = 1, .direct = true },
    .{ .kana = "さ", .text = "さ", .score = 1, .direct = true },
    .{ .kana = "し", .text = "し", .score = 1, .direct = true },
    .{ .kana = "す", .text = "す", .score = 1, .direct = true },
    .{ .kana = "せ", .text = "せ", .score = 1, .direct = true },
    .{ .kana = "そ", .text = "そ", .score = 1, .direct = true },
    .{ .kana = "た", .text = "た", .score = 1, .direct = true },
    .{ .kana = "ち", .text = "ち", .score = 1, .direct = true },
    .{ .kana = "つ", .text = "つ", .score = 1, .direct = true },
    .{ .kana = "て", .text = "て", .score = 1, .direct = true },
    .{ .kana = "と", .text = "と", .score = 1, .direct = true },
    .{ .kana = "な", .text = "な", .score = 1, .direct = true },
    .{ .kana = "に", .text = "に", .score = 1, .direct = true },
    .{ .kana = "ぬ", .text = "ぬ", .score = 1, .direct = true },
    .{ .kana = "ね", .text = "ね", .score = 1, .direct = true },
    .{ .kana = "の", .text = "の", .score = 1, .direct = true },
    .{ .kana = "は", .text = "は", .score = 1, .direct = true },
    .{ .kana = "ひ", .text = "ひ", .score = 1, .direct = true },
    .{ .kana = "ふ", .text = "ふ", .score = 1, .direct = true },
    .{ .kana = "へ", .text = "へ", .score = 1, .direct = true },
    .{ .kana = "ほ", .text = "ほ", .score = 1, .direct = true },
    .{ .kana = "ま", .text = "ま", .score = 1, .direct = true },
    .{ .kana = "み", .text = "み", .score = 1, .direct = true },
    .{ .kana = "む", .text = "む", .score = 1, .direct = true },
    .{ .kana = "め", .text = "め", .score = 1, .direct = true },
    .{ .kana = "も", .text = "も", .score = 1, .direct = true },
    .{ .kana = "や", .text = "や", .score = 1, .direct = true },
    .{ .kana = "ゆ", .text = "ゆ", .score = 1, .direct = true },
    .{ .kana = "よ", .text = "よ", .score = 1, .direct = true },
    .{ .kana = "ら", .text = "ら", .score = 1, .direct = true },
    .{ .kana = "り", .text = "り", .score = 1, .direct = true },
    .{ .kana = "る", .text = "る", .score = 1, .direct = true },
    .{ .kana = "れ", .text = "れ", .score = 1, .direct = true },
    .{ .kana = "ろ", .text = "ろ", .score = 1, .direct = true },
    .{ .kana = "わ", .text = "わ", .score = 1, .direct = true },
    .{ .kana = "を", .text = "を", .score = 1, .direct = true },
    .{ .kana = "ん", .text = "ん", .score = 1, .direct = true },
    .{ .kana = "が", .text = "が", .score = 1, .direct = true },
    .{ .kana = "ぎ", .text = "ぎ", .score = 1, .direct = true },
    .{ .kana = "ぐ", .text = "ぐ", .score = 1, .direct = true },
    .{ .kana = "げ", .text = "げ", .score = 1, .direct = true },
    .{ .kana = "ご", .text = "ご", .score = 1, .direct = true },
    .{ .kana = "ざ", .text = "ざ", .score = 1, .direct = true },
    .{ .kana = "じ", .text = "じ", .score = 1, .direct = true },
    .{ .kana = "ず", .text = "ず", .score = 1, .direct = true },
    .{ .kana = "ぜ", .text = "ぜ", .score = 1, .direct = true },
    .{ .kana = "ぞ", .text = "ぞ", .score = 1, .direct = true },
    .{ .kana = "だ", .text = "だ", .score = 1, .direct = true },
    .{ .kana = "で", .text = "で", .score = 1, .direct = true },
    .{ .kana = "ど", .text = "ど", .score = 1, .direct = true },
    .{ .kana = "ば", .text = "ば", .score = 1, .direct = true },
    .{ .kana = "び", .text = "び", .score = 1, .direct = true },
    .{ .kana = "ぶ", .text = "ぶ", .score = 1, .direct = true },
    .{ .kana = "べ", .text = "べ", .score = 1, .direct = true },
    .{ .kana = "ぼ", .text = "ぼ", .score = 1, .direct = true },
    .{ .kana = "ぱ", .text = "ぱ", .score = 1, .direct = true },
    .{ .kana = "ぴ", .text = "ぴ", .score = 1, .direct = true },
    .{ .kana = "ぷ", .text = "ぷ", .score = 1, .direct = true },
    .{ .kana = "ぺ", .text = "ぺ", .score = 1, .direct = true },
    .{ .kana = "ぽ", .text = "ぽ", .score = 1, .direct = true },
    .{ .kana = "っ", .text = "っ", .score = 1, .direct = true },
};

const neg_inf: f32 = -1e18;

fn isAscii(input: []const u8) bool {
    for (input) |b| if (b >= 0x80) return false;
    return true;
}

fn isVowel(b: u8) bool {
    return b == 'a' or b == 'i' or b == 'u' or b == 'e' or b == 'o';
}

/// ローマ字を greedy longest-match でかなに変換。
///   - 二重「nn」は ん を 1 つだけ出し、次の「n」は次の音節の先頭とする（konnichiwa → こんにちは）。
///   - 二重子音（kk, tt, ss, gg, zz, dd, bb, pp, mm）は小つ（っ）を 1 つ出し、
///     2 文字目の子音は次の音節の先頭として扱う（gakkou → がっこう）。
/// 結果は arena に確保される（次の convert で解放）。変換不可能なら空切片。
fn romajiToKana(state: *State, input: []const u8) error{OutOfMemory}!?[]const u8 {
    const sokuon_consonants = "kstgzbpm";
    const alloc = state.arena.allocator();
    const cap = input.len * 3 + 1; // かなは UTF-8 で 3 バイト、音節数は入力長以下
    var buf = try alloc.alloc(u8, cap);
    var len: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == 'n' and i + 1 < input.len and input[i + 1] == 'n') {
            @memcpy(buf[len..len + 3], "ん");
            len += 3;
            i += 1;
            continue;
        }
        // Sokuon (っ): a doubled consonant CC emits っ only when the kept second
        // consonant is followed by a vowel (i.e. it forms a real syllable).
        // Without the vowel check, an unknown run like "zzz" would misfire as っ.
        if (i + 1 < input.len and input[i] == input[i + 1] and
            std.mem.indexOfScalar(u8, sokuon_consonants, input[i]) != null and
            i + 2 < input.len and isVowel(input[i + 2]))
        {
            @memcpy(buf[len..len + 3], "っ");
            len += 3;
            i += 1;
            continue;
        }
        // Context-dependent "wa": after a vowel or 'n' it is the topic particle,
        // written は (konnichiwa -> こんにちは); elsewhere it is the syllable
        // わ (watashi -> わたし).
        if (input[i..].len >= 2 and std.mem.eql(u8, input[i .. i + 2], "wa")) {
            const is_particle = i > 0 and (isVowel(input[i - 1]) or input[i - 1] == 'n');
            const k: []const u8 = if (is_particle) "は" else "わ";
            @memcpy(buf[len .. len + 3], k);
            len += 3;
            i += 2;
            continue;
        }
        var matched = false;
        for (romaji_kana) |entry| {
            const r = entry.romaji;
            if (input[i..].len >= r.len and std.mem.eql(u8, input[i .. i + r.len], r)) {
                @memcpy(buf[len .. len + entry.kana.len], entry.kana);
                len += entry.kana.len;
                i += r.len;
                matched = true;
                break;
            }
        }
        if (!matched) i += 1;
    }
    return buf[0..len];
}

/// 切分 DAG 上で Viterbi を実行し、最適切分パスのセグメント索引（正順）を返す。
/// 入力全体を切分できないなら null。
fn viterbi(state: *const State, input: []const u8, allocator: Allocator) error{OutOfMemory}!?[]i32 {
    const N = input.len;
    if (N == 0) return null;

    var best = try allocator.alloc(f32, N + 1);
    defer allocator.free(best);
    var back = try allocator.alloc(i32, N + 1);
    defer allocator.free(back);
    for (best) |*b| b.* = neg_inf;
    best[0] = 0;
    for (back) |*b| b.* = -1;

    var i: usize = 1;
    while (i <= N) : (i += 1) {
        var s_idx: usize = 0;
        while (s_idx < state.segments.len) : (s_idx += 1) {
            const seg = state.segments[s_idx];
            const L = seg.kana.len;
            if (i < L) continue;
            if (!std.mem.eql(u8, input[i - L .. i], seg.kana)) continue;
            if (best[i - L] == neg_inf) continue;
            const cand = best[i - L] + seg.score;
            if (cand > best[i]) {
                best[i] = cand;
                back[i] = @as(i32, @intCast(s_idx));
            }
        }
    }

    if (best[N] == neg_inf) return null;

    // パスのセグメント数を数える
    var count: usize = 0;
    var pos = N;
    while (pos > 0) {
        const s_idx = @as(usize, @intCast(back[pos]));
        pos -= state.segments[s_idx].kana.len;
        count += 1;
    }

    // 末尾から先頭に埋めると自然に正順パスになる。呼び出し側が所有・解放。
    var path = try allocator.alloc(i32, count);
    var k: usize = count;
    pos = N;
    while (pos > 0) {
        const s_idx = @as(usize, @intCast(back[pos]));
        pos -= state.segments[s_idx].kana.len;
        k -= 1;
        path[k] = @as(i32, @intCast(s_idx));
    }
    return path;
}

fn convert(self: *Converter, allocator: Allocator, input: []const u8, out: *std.ArrayList(Candidate)) error{OutOfMemory}!void {
    const state = self.cast(State);
    // convert ごとに arena をリセット：前回の候補 text は呼び出し側が消費・解放済み。
    _ = state.arena.reset(.retain_capacity);

    // ローマ字モードなら先にかなへ変換。直接かなモードなら入力をそのまま読みとする。
    const kana: ?[]const u8 = if (isAscii(input)) blk: {
        const kana_conv = try romajiToKana(state, input) orelse return;
        if (kana_conv.len == 0) return;
        break :blk kana_conv;
    } else input;

    const path = try viterbi(state, kana.?, allocator) orelse return;
    defer allocator.free(path);

    // 各セグメントの漢字/仮名を連結
    var total_len: usize = 0;
    var all_direct = true;
    for (path) |raw_idx| {
        const seg = state.segments[@as(usize, @intCast(raw_idx))];
        total_len += seg.text.len;
        if (!seg.direct) all_direct = false;
    }
    var text_buf = try state.arena.allocator().alloc(u8, total_len);
    var pos: usize = 0;
    var total_score: f32 = 0;
    for (path) |raw_idx| {
        const seg = state.segments[@as(usize, @intCast(raw_idx))];
        std.mem.copyForwards(u8, text_buf[pos .. pos + seg.text.len], seg.text);
        pos += seg.text.len;
        total_score += seg.score;
    }

    const kind: CandidateKind = if (all_direct) .direct else if (path.len == 1) .word else .sentence;
    try out.append(allocator, Candidate{
        .text = text_buf,
        .reading = input,
        .score = total_score,
        .kind = kind,
    });
}

fn destroy(self: *Converter) void {
    const state = self.cast(State);
    state.arena.deinit();
    self.allocator.destroy(state);
    self.allocator.destroy(self);
}

const vtable = &Converter.VTable{ .convert = convert, .destroy = destroy };

pub fn make(allocator: Allocator) !*Converter {
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.segments = &source_segments;
    state.arena = std.heap.ArenaAllocator.init(allocator);
    const self = try allocator.create(Converter);
    errdefer allocator.destroy(self);
    self.* = .{ .name = "Japanese", .vtable = vtable, .data = state, .allocator = allocator };
    return self;
}

const std_tests = std.testing;

test "romaji nihon -> 日本" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "nihon");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqual(@as(usize, 1), out.items.len);
    try std_tests.expectEqualStrings("日本", out.items[0].text);
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "romaji sakura -> 桜" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "sakura");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("桜", out.items[0].text);
}

test "romaji watashi -> 私" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "watashi");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("私", out.items[0].text);
}

test "direct-kana にほん -> 日本" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "にほん");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("日本", out.items[0].text);
}

test "romaji without kanji -> direct kana (konnichiwa -> こんにちは)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "konnichiwa");
    defer out.deinit(gpa.allocator());
    // "wa" after a vowel is the topic particle は (contextual wa fix).
    try std_tests.expectEqualStrings("こんにちは", out.items[0].text);
    try std_tests.expectEqual(CandidateKind.direct, out.items[0].kind);
}

test "unknown romaji -> no candidates" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "qqq");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqual(@as(usize, 0), out.items.len);
}

test "romaji hon -> 本" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "hon");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("本", out.items[0].text);
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "romaji gakkou -> 学校 (sokuon)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.destroy();
    var out = try c.convert(gpa.allocator(), "gakkou");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqual(@as(usize, 1), out.items.len);
    try std_tests.expectEqualStrings("学校", out.items[0].text);
    try std_tests.expectEqualStrings("gakkou", out.items[0].reading);
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}
