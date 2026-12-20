//! 中文拼音输入法（P1）。
//!
//! 把拼音输入串通过「音节切分 → 词库映射 → 最优路径（k-best Viterbi）」转成中文候选。
//!
//! 模型：
//!   - 词库同时收录「多音节词」（如 nihao→你好）与「单音节字/同音字」（如 ni→你、ni→泥）。
//!   - 对输入串的位置 0..N 做动态规划（等价于在切分 DAG 上跑 k-best Viterbi）：
//!     best[0] = 0
//!     best[i] = 所有满足 input[i-L..i] == 拼音 且不跨越 `'` 分隔符的段 s 中的前 K 优
//!   - 用堆按分值从高到低枚举完整路径，得到多条候选句（同音字候选就是这样出来的：
//!     shi → 是/时/十/事…，每条都是独立的完整路径）。
//!   - 多音节词的分值远高于其拆散成单字之和，因此整词优先，只有当整词不在词库时才会
//!     退回逐字直输。
//!   - `'` 是硬边界：xi'an = xi + an（西安），xian = 先。段永不允许跨越分隔符。
//!
//! 用户词库与频度（词库 / 常用）：
//!   - `setUserWord` / `learnChoice` 维护 pinyin→text 的用户词表，每条带提交次数。
//!     用户词基础分 300 + 每次提交 +25，压过一切内置词条——用户选过的永远排前面。
//!   - 用户提交原始读音（拼音==文本）时不学习：asdf→asdf 不是词。
//!   - 引擎负责把这张表持久化到 `%LOCALAPPDATA%\MarinIME\user_zh.txt`（见 userdata.zig）。
//!
//! 候选的 `text` 在 State 的 arena 中构造；每次 convert 先重置 arena，
//! 因此调用方必须在下一次 convert 之前消费并释放上一个列表。

const std = @import("std");
const converter = @import("../converter.zig");
const Candidate = converter.Candidate;
const Converter = converter.Converter;
const CandidateKind = Candidate.Kind;
const Allocator = std.mem.Allocator;
const syllables = @import("syllables.zig");

/// Longest reading / candidate text, mirrored from protocol.zig so this pure
/// module stays importable without the wire format.
const max_reading: usize = 96;
const max_text: usize = 64;

const Seg = struct {
    pinyin: []const u8,
    text: []const u8,
    score: f32,
    /// First letter of every syllable: "nihao" -> "nh". This is the whole
    /// basis of 简拼 (abbreviation input): `nh` finds 你好, `ws` finds 我是.
    /// Computed by the generator from the syllable boundaries the upstream
    /// data already carries, so it is exact rather than guessed.
    initials: []const u8 = "",
    /// Score used when this entry is reached through 简拼 (abbreviation). It is
    /// anchored to `score` so an abbreviation can never outscore an exact match
    /// of the same reading (which would crowd the exact word out of the DP beam).
    /// Only hot phrases (`abbrev_priority_words`) get a bonus on top, which is
    /// what lifts 你好/我是 to the top of their initial group (你好 above 女孩,
    /// 我是 above 猥琐) without disturbing any exact-typed match.
    abbrev_score: f32 = 0,
    /// Canonical pinyin for user words (derived from the text, e.g. 好吃吗 ->
    /// `haochima`), used to tell "the reading spells exactly this phrase" apart
    /// from "the reading merely shares the phrase's initials". Empty for
    /// built-in entries, whose `pinyin` is already canonical.
    canon: []const u8 = "",
};

/// One user-dictionary entry: a pinyin→text pair the user committed, with how
/// often. The strings are owned by the State and freed on destroy.
const UserWord = struct {
    pinyin: []const u8,
    text: []const u8,
    count: u32,
};

pub const State = struct {
    segments: []const Seg,
    /// Bucket index over `segments`. Built once at load time from the file's
    /// own sort order. Without it every keystroke would run segMatch over all
    /// 139k entries - hundreds of milliseconds per key.
    ///
    /// Heap allocated on purpose: the table is 140 KB, which is a third of a
    /// default thread stack and enough to crash the process when returned by
    /// value.
    index: *Index,
    /// [first - 'a'] -> every entry starting with that letter, any length.
    /// Prefix completion ("nih" -> 你好) needs this; the (first, second,
    /// length) index cannot answer "anything starting with n".
    by1: [26]Range,
    /// 简拼 table: initials -> segment indices, best first. `ws` looks up "ws"
    /// here and lands on 我是 without touching the dictionary at all, which is
    /// what makes abbreviation input O(1) instead of another full scan.
    abbrev: std.StringHashMapUnmanaged([]const u32),
    /// The 420 legal syllables. Only used to split a pinyin string that arrives
    /// without boundaries, i.e. a user-dictionary entry the adapter recorded
    /// from raw keystrokes.
    syl_set: std.StringHashMapUnmanaged(void),
    /// Hot-phrase priority bonuses (see `abbrev_priority_words`). Keys point into
    /// the static array above, so they are never individually freed.
    abbrev_priority: std.StringHashMapUnmanaged(f32) = .{},
    /// text -> pinyin for the built-in dictionary (first reading wins). Lets a
    /// user word's Chinese text be turned back into its canonical pinyin at match
    /// time, so a phrase learned under a mistyped or abbreviated reading still
    /// matches whatever the user actually types (`hcma` -> `haochima`). Keys and
    /// values are slices into `dict_bytes`, which lives for the whole process.
    text_index: std.StringHashMapUnmanaged([]const u8) = .{},
    /// User dictionary, in insertion order. `userWords` hands it to the
    /// persistence layer verbatim.
    user: std.ArrayList(UserWord),
    /// "pinyin\x1ftext" → index into `user`, so a repeated commit bumps the
    /// existing entry instead of adding a duplicate. Keys are owned.
    user_index: std.StringHashMap(usize),
    arena: std.heap.ArenaAllocator,
    allocator: Allocator,
    /// Largest log-frequency in the built-in dictionary, recorded once at load
    /// time. User words met as fragments are scored against it, so it is the
    /// ceiling they have to beat (see `builtinScale`).
    max_lf: f32 = 0,

    fn deinit(self: *State) void {
        for (self.user.items) |w| {
            self.allocator.free(w.pinyin);
            self.allocator.free(w.text);
        }
        self.user.deinit(self.allocator);
        var it = self.user_index.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.user_index.deinit();

        var ai = self.abbrev.valueIterator();
        while (ai.next()) |list| self.allocator.free(list.*);
        self.abbrev.deinit(self.allocator);
        self.syl_set.deinit(self.allocator);
        self.abbrev_priority.deinit(self.allocator);
        self.text_index.deinit(self.allocator);
        self.allocator.free(self.segments);
        self.allocator.destroy(self.index);

        self.arena.deinit();
    }
};

/// The dictionary, generated by tools/gen_chinese_dict.py.
///
/// One entry per line: `pinyin<TAB>text<TAB>freq<TAB>initials`. Embedded at
/// compile time so `zig build test` needs no data files at runtime, exactly
/// like the English dictionary.
///
/// The rows are pre-sorted by (first letter, second letter, compact length,
/// pinyin, -freq, text). `buildIndex` depends on that: it walks the array once
/// and records where each bucket starts and ends. A file that is not sorted
/// this way does not fail loudly - it just makes every lookup read the wrong
/// bucket - so the sort order is part of the contract with the generator.
const dict_bytes = @embedFile("../dict/chinese.txt");

/// Longest compact pinyin in the generated dictionary. Rows longer than this
/// are skipped at load time; the generator already caps at the same number.
const max_seg_len: usize = 24;

const no_range: u32 = std.math.maxInt(u32);

/// Half-open run of `segments` sharing one (first, second, length) key.
const Range = struct { start: u32 = no_range, end: u32 = 0 };

/// [first - 'a'][second - 'a' + 1][compact length]. Column 0 means "no second
/// letter" and holds the one-letter readings (a, o, e, m, n); columns 1..26 map
/// to a..z. Splitting them apart matters: `n` alone is a reading, but so is
/// every `na*`/`ne*` word, and mixing them into one bucket would make a
/// one-letter lookup scan them all.
const Index = [26][27][max_seg_len + 1]Range;


const neg_inf: f32 = -1e18;

// ---- scoring ----
//
// Every number here is a ranking decision. `single_char_bonus` decides a
// one-syllable reading; the rest shape word-versus-word ranking.
//
// `word_per_syl` is deliberately 0: paying a word *per syllable* made length
// beat frequency, so `xihuanma` came back as 西湖暗骂 (two two-syllable words)
// instead of 喜欢吗 (one word plus the particle 吗) — reported 2026-10-31.
// `split_penalty` alone already keeps a word ahead of the characters it would
// be split into, so the syllable term was buying nothing but length bias.
const single_base: f32 = 30;
const single_freq_weight: f32 = 7;
const word_base: f32 = 40;
const word_per_syl: f32 = 0;
const word_freq_weight: f32 = 2;

/// Applied to single characters when the whole reading is one legal syllable,
/// and subtracted when the user typed a separator instead. `xian` -> 先,
/// `xi'an` -> 西安.
const single_char_bonus: f32 = 150;

/// Every extra segment in a path costs this much.
///
/// Without it, splitting the reading into more pieces always scores higher
/// simply because there are more terms to add: `nihao` came back as 你和蔼哦
/// (four characters, ~262 points) instead of 你好 (~171). A word has to beat
/// the characters it is made of, and this is what enforces it.
///
/// 200 rather than 100: one segment can collect at most ~190 points of user
/// bonus plus dictionary scale (`a` -> 啊 after 13 commits scored 159 against a
/// plain character's ~67), so at 100 an extra segment paid for itself. That is
/// how `xihuanma` came back as 西湖啊嗯唔啊 — two learned fragments and two
/// characters beat 喜欢吗 (reported 2026-10-31). The penalty has to stay above
/// what one fragment can earn.
const split_penalty: f32 = 200;

/// Abbreviation quality. An entry whose syllable count equals the number of
/// letters typed is an exact abbreviation (`nh` for ni+hao); anything else is a
/// mixed spelling (`wshi` = w + shi) and therefore a weaker guess.
const abbrev_exact: f32 = 0.85;
const abbrev_mixed: f32 = 0.6;

/// A flat penalty on every abbreviation step. Abbreviation is a *fallback*: a
/// reading that also parses exactly must prefer the exact word (`zhongguo` ->
/// 中国, `xian` -> 先), never an abbreviation assembly of the same letters.
/// Without this, high-scoring multi-segment abbreviation paths crowd the exact
/// match out of the DP beam entirely. The penalty is large enough to guarantee
/// that, yet small enough that a pure-abbreviation reading (`nh`, `ws` - which
/// have no exact parse at all) still emits candidates that beat prefix
/// completions. Because it is flat, it never changes the *relative* order
/// inside a group, so 你好 still leads `nh` and 我是 still leads `ws`.
const abbrev_penalty: f32 = 2000;

/// Extra penalty for an abbreviation match that covers only a single letter
/// (`z` -> 职/这/中…). A bare initial matches a huge swarm of words, so letting
/// it combine freely reproduces the "five random characters" pathology: `zybhb`
/// used to come back as 职业病汇报 instead of the whole phrase its initials
/// spell. Pushing single-letter fragments down keeps abbreviation parses built
/// from real multi-character words on top; the rare case where a single letter
/// is the only way to cover a position still works, just ranked lower.
const abbrev_single_penalty: f32 = 1200;

/// A short, hand-curated list of everyday phrases that a human typing the
/// initials almost always means. Corpus frequency alone cannot surface them:
/// 你好 (332k) sits below 女孩/你会/你还, and 好/和/会 are equally common
/// characters, so no automatic signal ranks 你好 above 你和 when the user types
/// `nh`. Production IMEs do exactly this - a hot-phrase priority list - so we
/// do too. The bonus only ever applies inside abbreviation scoring, so it lifts
/// these words within their own initial group (你好 above 你和 for `nh`) without
/// disturbing exact-typed or single-syllable matches.
const abbrev_priority_words = [_][]const u8{
    "你好", "谢谢", "再见", "请问", "什么", "怎么", "我们", "你们",
    "他们", "自己", "因为", "所以", "但是", "如果", "可以", "知道",
    "时候", "现在", "没有", "这个", "那个", "一个", "不是", "还是",
    "已经", "对于", "虽然", "并且", "或者", "一直", "真的", "觉得",
    "应该", "通过", "由于", "以及", "进行", "成为", "目前", "表示",
    "我是", "我想", "我要", "我在", "一些", "出来", "起来", "过来",
};
const abbrev_priority_bonus: f32 = 40;

/// Longest abbreviation key. Eight syllables covers 中华人民共和国 and friends.
const max_initials: usize = 8;
/// Longest single syllable (chuang, shuang). Only used when splitting a pinyin
/// string that arrived without boundaries.
const max_syllable_len: usize = 6;

/// A user word that covers the *whole* reading - the pair the user actually
/// committed for exactly these keystrokes - is scored far above every built-in,
/// high enough to beat the single-character bonus too (`xian` learned as 西安
/// still leads `xian`).
const user_word_base: f32 = 300;
/// Each further commit of the same pair pushes it higher: the 常用 mechanism.
const user_word_per_commit: f32 = 25;

/// The same word met as a *fragment* of a longer reading is scored on the
/// built-in scale for its syllable count instead, plus this flat bonus. The
/// bonus beats every built-in entry with the same pinyin (the dictionary's own
/// ceiling is `builtinScale`), which keeps a learned 你好 ahead of the built-in
/// 你好 inside `nihaoma`, while leaving the split penalties and the
/// single-character bonus to judge the rest of the path.
///
/// The alternative - the flat 300 everywhere - is the bug this replaces: a
/// learned `a` -> 啊 then carried ~325 points, several times the best built-in
/// single character, so the DP glued it onto any reading containing that
/// letter. `xian` came back as 西啊嗯 and `shijian` as 实际啊嗯 - a learned
/// fragment outscoring the syllable it was sitting inside.
const user_word_bonus: f32 = 30;
/// Commits still climb a fragment's score, but only within the dictionary's own
/// scale, and only far enough to order a user's variants of one reading.
const user_word_per_commit_scaled: f32 = 5;
const user_word_commit_cap: f32 = 10;

/// Alternatives kept per input position by the k-best DP.
///
/// This is *not* a cap on candidates. It is how many alternative
/// segmentations of the same prefix survive at one position; every surviving
/// complete path becomes one candidate, and the prefix pass adds more. A
/// single-syllable reading does not use the DP at all (see the shortcut in
/// `convert`), so `ke` is not bounded by this number.
///
/// 48 rather than 24: the reply carries 512 candidates and the prefix pass
/// adds at most 32, so 48 + 32 still fits. 24 was small enough that a
/// three-syllable reading ran out of distinct parses before the window was
/// full, and it also overflowed the 4-bit parent-rank field below (fixed to
/// 6 bits).
const beam: usize = 48;
/// Complete sentences enumerated per convert, before prefix completions. Kept
/// equal to `beam`: a narrower cap would silently discard the extra paths the
/// wider beam just paid for.
const max_sentences: usize = 48;
/// Ceiling on heap pops so a pathological input cannot spin the enumeration.
const max_pops: usize = 1024;

/// Bits reserved for the parent rank in a packed `from` entry. Six covers a
/// beam of up to 64; the rest of the u16 holds how many compact characters
/// the segment consumed.
const rank_bits: u4 = 6;
const rank_mask: u16 = (1 << rank_bits) - 1;

/// 前缀候选的上限。窗口一页 10 行，多算没有意义，但留些余量让排序
/// 能在截断前把最相关的排到前面。
const max_prefix_candidates: usize = 32;

/// 半截音节补全的上限。一个 `z` 能长成近四十个音节（za/zai/zhan/zhuo…），
/// 一个都不能少：`hewoz` 少了 `zou` 就少了 和我走，而 和我走 正是用户在拼的
/// 那个词。窗口一页九行，多的部分翻页看。
const max_tail_syllables: usize = 48;
const max_tail_candidates: usize = 32;
/// 超过这个长度的前缀候选是整句（和我一样），再接一个音节就成了没人会
/// 打的短语，所以只接短词。
const max_tail_seed_bytes: usize = 9;

/// 半截音节补全的两档权重。
///
/// 第一档：前缀加音节正好是一个词条（ni + hao = 你好）。用户其实就是在拼
/// 这个词，所以它必须排在任何「前缀 + 单字」组合之前 —— 组合分是从前缀候选
/// 的分值推出来的，而单字前缀带着 150 的单音节加成，靠自然分值压不住。
/// 第二档：词库里没有这个词（hewo + zou），只能拿前缀最好的词接上该音节
/// 最常用的字（和我走）。半权：单字本身是猜的，不该顶掉真正拼出来的词。
const tail_exact_bonus: f32 = 600;
const tail_char_weight: f32 = 0.5;

/// 整串精确匹配的加成。前缀匹配的分值最高也就 200 左右，这个加成保证
/// 「输入已经拼完整」的结果永远排第一，不会被更长的词条挤下去。
const exact_bonus: f32 = 10_000;

/// 按分值降序（稳定排序，同分保持词库顺序）。
fn higherScore(_: void, a: Candidate, b: Candidate) bool {
    return a.score > b.score;
}

/// One user word's effective score, for a word that covers the whole reading.
fn userScore(w: UserWord) f32 {
    return user_word_base + @as(f32, @floatFromInt(w.count)) * user_word_per_commit;
}

/// The best score any built-in entry of `syllable_count` syllables can reach.
/// `loadDictionary` records the dictionary's largest log-frequency, so this is
/// an upper bound rather than an average.
fn builtinScale(max_lf: f32, syllable_count: usize) f32 {
    if (syllable_count <= 1) return single_base + single_freq_weight * max_lf;
    return word_base +
        word_per_syl * @as(f32, @floatFromInt(syllable_count)) +
        word_freq_weight * max_lf;
}

/// "pinyin<US>text" into `buf`. US (0x1f) cannot occur in pinyin or Chinese
/// text, so it is an unambiguous separator.
fn userKey(buf: []u8, pinyin: []const u8, text: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}\x1f{s}", .{ pinyin, text }) catch null;
}

/// Insert or replace a user word. Used both by the loader (exact counts from
/// disk) and, through `learnChoice`, by the commit path.
pub fn setUserWord(self: *Converter, pinyin: []const u8, text: []const u8, count: u32) void {
    if (pinyin.len == 0 or text.len == 0) return;
    const state = self.cast(State);
    var key_buf: [max_reading + max_text + 1]u8 = undefined;
    const key = userKey(&key_buf, pinyin, text) orelse return;

    if (state.user_index.get(key)) |idx| {
        state.user.items[idx].count = count;
        return;
    }
    const kp = state.allocator.dupe(u8, key) catch return;
    const wp = state.allocator.dupe(u8, pinyin) catch {
        state.allocator.free(kp);
        return;
    };
    const tp = state.allocator.dupe(u8, text) catch {
        state.allocator.free(kp);
        state.allocator.free(wp);
        return;
    };
    state.user.append(state.allocator, .{ .pinyin = wp, .text = tp, .count = count }) catch {
        state.allocator.free(kp);
        state.allocator.free(wp);
        state.allocator.free(tp);
        return;
    };
    if (state.user_index.put(kp, state.user.items.len - 1)) |_| {} else |_| {
        // The index is what makes a second commit bump the count instead of
        // adding a twin entry, so an entry without it is worse than none.
        _ = state.user.pop();
        state.allocator.free(kp);
        state.allocator.free(wp);
        state.allocator.free(tp);
    }
}

/// The user committed `text` for reading `pinyin`: bump its count so it ranks
/// higher next time (and create it when it is new). A raw commit (the reading
/// itself, no conversion) teaches nothing: "asdf" to "asdf" is not a word,
/// and storing it would fill the dictionary with typos.
pub fn learnChoice(self: *Converter, pinyin: []const u8, text: []const u8) void {
    if (pinyin.len == 0 or text.len == 0) return;
    if (std.mem.eql(u8, pinyin, text)) return;
    const state = self.cast(State);
    var key_buf: [max_reading + max_text + 1]u8 = undefined;
    const key = userKey(&key_buf, pinyin, text) orelse return;
    if (state.user_index.get(key)) |idx| {
        const w = &state.user.items[idx];
        if (w.count < std.math.maxInt(u32)) w.count += 1;
        return;
    }
    setUserWord(self, pinyin, text, 1);
}

/// The user dictionary, in insertion order: what the persistence layer
/// writes to disk.
pub fn userWords(self: *Converter) []const UserWord {
    return self.cast(State).user.items;
}

pub fn userWordCount(self: *Converter) usize {
    return self.cast(State).user.items.len;
}

/// Delete one user-dictionary entry. Returns false when it was not there, so
/// the adapter can tell "deleted" from "there was nothing to delete" —
/// Shift+digit on a candidate the user never taught must not silently claim
/// it removed something.
pub fn forgetUserWord(self: *Converter, pinyin: []const u8, text: []const u8) bool {
    if (pinyin.len == 0 or text.len == 0) return false;
    const state = self.cast(State);
    var key_buf: [max_reading + max_text + 1]u8 = undefined;
    const key = userKey(&key_buf, pinyin, text) orelse return false;
    const idx = state.user_index.get(key) orelse return false;
    removeUserAt(state, idx);
    return true;
}

/// Delete by text alone, for a candidate the user reached through an
/// abbreviation (`jh` → 嘉豪 while the entry was learned under `jiahao`).
/// The reading the adapter holds at that moment is not the reading the entry
/// was stored with, so an exact key match would fail and Shift+digit would
/// claim there was nothing to delete.
pub fn forgetUserWordByText(self: *Converter, text: []const u8) bool {
    if (text.len == 0) return false;
    const state = self.cast(State);
    for (state.user.items, 0..) |w, idx| {
        if (std.mem.eql(u8, w.text, text)) {
            removeUserAt(state, idx);
            return true;
        }
    }
    return false;
}

fn removeUserAt(state: *State, idx: usize) void {
    const w = state.user.orderedRemove(idx);
    state.allocator.free(w.pinyin);
    state.allocator.free(w.text);

    // Every index after `idx` shifted down, so the map has to be rebuilt. The
    // user dictionary holds dozens of entries, never thousands — rebuilding is
    // cheaper and far less error-prone than tracking the shift.
    var it = state.user_index.keyIterator();
    while (it.next()) |k| state.allocator.free(k.*);
    state.user_index.clearRetainingCapacity();
    for (state.user.items, 0..) |item, i| {
        var kb: [max_reading + max_text + 1]u8 = undefined;
        const k2 = userKey(&kb, item.pinyin, item.text) orelse continue;
        const kp = state.allocator.dupe(u8, k2) catch continue;
        state.user_index.put(kp, i) catch state.allocator.free(kp);
    }
}

/// One-key-apart substitutions, so `ks` can be read as `kai` when the user
/// fat-fingers a neighbouring key. Rows follow a US QWERTY layout.
const key_rows = [_][]const u8{
    "qwertyuiop",
    "asdfghjkl",
    "zxcvbnm",
};

/// Neighbouring letters of `ch` on a US keyboard (left, right, and the two
/// diagonals above/below).
fn keyNeighbours(ch: u8, out: *[8]u8) usize {
    var n: usize = 0;
    for (key_rows) |row| {
        const pos = std.mem.indexOfScalar(u8, row, ch) orelse continue;
        if (pos > 0) {
            out[n] = row[pos - 1];
            n += 1;
        }
        if (pos + 1 < row.len) {
            out[n] = row[pos + 1];
            n += 1;
        }
        // The rows are offset by half a key, so the letter "below" sits at the
        // same index and the one before it.
        const below = switch (row[0]) {
            'q' => key_rows[1],
            'a' => key_rows[2],
            else => "",
        };
        if (below.len > 0) {
            if (pos < below.len) {
                out[n] = below[pos];
                n += 1;
            }
            if (pos > 0 and pos - 1 < below.len) {
                out[n] = below[pos - 1];
                n += 1;
            }
        }
    }
    return n;
}

/// Guess what the user meant when `reading` is not spellable at all.
///
/// Only called when the reading produced no candidates whatsoever, so a
/// legitimate abbreviation (`jh`, `nh`) never reaches it — those always find
/// something. The edits are tried in order of how likely they are to be the
/// real intent:
///
///   1. swapping two adjacent letters — `kia` → `kai`, `abn` → `ban`, the
///      classic fast-typing slip;
///   2. dropping one letter — `nihao` typed as `nhao`;
///   3. inserting one letter — `bn` for `ban`;
///   4. replacing one letter with a keyboard neighbour — `ks` for `kai`.
///
/// The first variant that splits into legal syllables wins. Returns a slice
/// of `buf`, or null when nothing plausible was found (the reading is simply
/// not Chinese, and the adapter should keep showing it verbatim).
pub fn correctReading(self: *Converter, reading: []const u8, buf: []u8) ?[]const u8 {
    const state = self.cast(State);
    if (reading.len < 2 or reading.len > buf.len) return null;
    var tmp: [max_initials]u8 = undefined;
    // Already spellable: nothing to correct.
    if (initialsOf(state, reading, &tmp) != null) return null;
    // A separator or a non-letter means the user is being deliberate.
    for (reading) |ch| {
        if (ch < 'a' or ch > 'z') return null;
    }
    const n = reading.len;

    // 1) Adjacent transposition.
    var i: usize = 0;
    while (i + 1 < n) : (i += 1) {
        @memcpy(buf[0..n], reading[0..n]);
        const t = buf[i];
        buf[i] = buf[i + 1];
        buf[i + 1] = t;
        if (initialsOf(state, buf[0..n], &tmp) != null) return buf[0..n];
    }

    // 2) Deletion.
    if (n > 2) {
        i = 0;
        while (i < n) : (i += 1) {
            const m = n - 1;
            @memcpy(buf[0..i], reading[0..i]);
            @memcpy(buf[i..m], reading[i + 1 .. n]);
            if (initialsOf(state, buf[0..m], &tmp) != null) return buf[0..m];
        }
    }

    // 3) Insertion — one missing letter (`bn` → `ban`).
    if (n + 1 <= buf.len) {
        i = 0;
        while (i <= n) : (i += 1) {
            var ch: u8 = 'a';
            while (ch <= 'z') : (ch += 1) {
                const m = n + 1;
                @memcpy(buf[0..i], reading[0..i]);
                buf[i] = ch;
                @memcpy(buf[i + 1 .. m], reading[i..n]);
                if (initialsOf(state, buf[0..m], &tmp) != null) return buf[0..m];
            }
        }
    }

    // 4) Neighbouring-key substitution.
    i = 0;
    while (i < n) : (i += 1) {
        var nb: [8]u8 = undefined;
        const cnt = keyNeighbours(reading[i], &nb);
        for (nb[0..cnt]) |ch| {
            @memcpy(buf[0..n], reading[0..n]);
            buf[i] = ch;
            if (initialsOf(state, buf[0..n], &tmp) != null) return buf[0..n];
        }
    }
    return null;
}

/// Keep one slot of the k-best table sorted (descending). Strict `>` keeps
/// insertion stable: on a tie the earlier segment / rank wins.
fn insertSlot(row_best: *[beam]f32, row_back: *[beam]i32, row_from: *[beam]u16, cand: f32, seg_idx: usize, from_rank: u16) void {
    if (cand <= row_best[beam - 1]) return;
    var pos: usize = beam - 1;
    while (pos > 0 and cand > row_best[pos - 1]) : (pos -= 1) {
        row_best[pos] = row_best[pos - 1];
        row_back[pos] = row_back[pos - 1];
        row_from[pos] = row_from[pos - 1];
    }
    row_best[pos] = cand;
    row_back[pos] = @intCast(seg_idx);
    row_from[pos] = from_rank;
}

/// A node of the k-best table being enumerated: "reach compact position `i`
/// with rank `k`".
const Node = struct { score: f32, i: usize, k: u8 };

/// Max-heap over Nodes by score, fixed capacity. Hand-rolled because the
/// enumeration order is the whole point and `std.PriorityQueue`'s context
/// API changes between Zig releases.
const PathHeap = struct {
    items: [max_pops]Node = undefined,
    len: usize = 0,

    fn push(self: *PathHeap, item: Node) void {
        if (self.len >= max_pops) return;
        var pos = self.len;
        self.len += 1;
        while (pos > 0) {
            const parent = (pos - 1) / 2;
            if (item.score <= self.items[parent].score) break;
            self.items[pos] = self.items[parent];
            pos = parent;
        }
        self.items[pos] = item;
    }

    fn pop(self: *PathHeap) Node {
        const top = self.items[0];
        self.len -= 1;
        const last = self.items[self.len];
        var pos: usize = 0;
        while (true) {
            const left = pos * 2 + 1;
            if (left >= self.len) break;
            const right = left + 1;
            var child = left;
            if (right < self.len and self.items[right].score > self.items[left].score) child = right;
            if (last.score >= self.items[child].score) break;
            self.items[pos] = self.items[child];
            pos = child;
        }
        self.items[pos] = last;
        return top;
    }
};

/// The compact reading plus where its syllable separators are.
///
/// `'` is a separator, not a letter: it is stripped from the string that is
/// matched against the dictionary, and `bpos` lists the compact indices
/// where one sat (index k means "between compact[k-1] and compact[k]").
///
/// Matching a dictionary entry against the reading is then a single walk
/// (`segMatch`): an apostrophe in the entry must consume a separator in the
/// reading at exactly that spot, and the reading may not have a separator
/// the entry does not ask for. That is what makes xi'an = xi+an (西安),
/// xian = 先, and a dictionary entry like "xi'an" match only a reading that
/// was typed with the separator.
const Compact = struct {
    bytes: [max_reading]u8 = undefined,
    len: usize = 0,
    /// Sorted compact indices where a separator sits between compact[k-1]
    /// and compact[k].
    bpos: [max_reading + 1]usize = undefined,
    bpos_len: usize = 0,
    /// Compact index where the last chunk starts (prefix matching uses
    /// everything after the final `'`).
    last_chunk: usize = 0,

    fn build(input: []const u8) Compact {
        var c = Compact{};
        var n: usize = 0;
        for (input) |ch| {
            if (ch == '\'') {
                // A separator only counts between syllables: a leading one
                // is ignored, not an empty syllable. A run of them is ONE
                // boundary — `xi'''huan'''''ma` means xi|huan|ma, exactly what
                // the display shows. Recording a boundary per character made
                // `countSeparators` see five of them, so every entry needed
                // five syllables to be allowed and the whole reading fell
                // through to the prefix pass, which offered only `ma*`
                // completions (reported 2026-10-31).
                if (n > 0 and (c.bpos_len == 0 or c.bpos[c.bpos_len - 1] != n)) {
                    c.bpos[c.bpos_len] = n;
                    c.bpos_len += 1;
                }
                continue;
            }
            if (n >= max_reading) break;
            c.bytes[n] = ch;
            n += 1;
        }
        c.len = n;
        c.last_chunk = if (c.bpos_len > 0) c.bpos[c.bpos_len - 1] else 0;
        return c;
    }
};

/// Length of a dictionary pinyin with its separators removed.
fn compactLen(p: []const u8) usize {
    var n: usize = 0;
    for (p) |c| {
        if (c != '\'') n += 1;
    }
    return n;
}

/// Match dictionary pinyin `p` against the compact reading ending at `i`.
/// Returns the compact length, or 0 when it does not match.
///
/// An apostrophe in the *entry* is a demand: the reading must have a syllable
/// boundary at exactly that point. A separator in the *reading* that the entry
/// does not ask for is allowed only when the entry has enough syllables to own
/// a boundary there — `syl_count` is the entry's syllable count (the length of
/// its initials).
///
/// That one rule covers both cases the old "ignore extra separators" rule got
/// half right and half wrong:
///   * `xi'an` keeps 西安 (2 syllables, so a boundary inside `xian` is real)
///     and drops 先 (1 syllable — the reading says xi|an, and 先 is not that);
///   * `w'a'n'` drops 万 entirely: two boundaries inside `wan` would need three
///     syllables, so the reading falls through to the abbreviation pass and
///     resolves chunk by chunk (我|爱|你) instead of collapsing back to `wan`.
fn segMatch(p: []const u8, syl_count: usize, compact: *const Compact, i: usize) usize {
    const L = compactLen(p);
    if (L == 0 or i < L) return 0;
    var k = i - L;
    const start = k;
    const syl = if (syl_count == 0) 1 else syl_count;
    // Separators strictly inside the span (the one at `start` is the boundary
    // *before* this syllable and belongs to the previous segment).
    if (countSeparators(compact, start, i) + 1 > syl) return 0;
    // Set when the entry just consumed a separator sitting at `k`; the letter
    // that follows it is the one allowed to cross that boundary.
    var sep_paid: bool = false;
    for (p) |c| {
        if (c == '\'') {
            if (!hasSeparator(compact, k)) return 0;
            sep_paid = true;
            continue;
        }
        sep_paid = false;
        if (k >= i or compact.bytes[k] != c) return 0;
        k += 1;
    }
    return L;
}

/// True when the reading has a syllable boundary between compact[k-1] and
/// compact[k].
fn hasSeparator(compact: *const Compact, k: usize) bool {
    for (compact.bpos[0..compact.bpos_len]) |b| {
        if (b == k) return true;
    }
    return false;
}

/// True when any separator sits strictly inside the compact span [j, i).
fn separatorInside(compact: *const Compact, j: usize, i: usize) bool {
    return countSeparators(compact, j, i) > 0;
}

/// Number of separators strictly inside the compact span [j, i). The one at
/// `j` is the boundary *before* the span and does not count.
fn countSeparators(compact: *const Compact, j: usize, i: usize) usize {
    var c: usize = 0;
    for (compact.bpos[0..compact.bpos_len]) |b| {
        if (b > j and b < i) c += 1;
    }
    return c;
}

/// True when every chunk between separators is exactly one letter — the shape
/// of an abbreviation the user spelled out (`w'a'n'`, `a'w`).
fn allChunksSingle(compact: *const Compact) bool {
    var prev: usize = 0;
    for (compact.bpos[0..compact.bpos_len]) |b| {
        if (b - prev != 1) return false;
        prev = b;
    }
    return compact.len == prev + 1;
}

fn convert(self: *Converter, allocator: Allocator, input: []const u8, out: *std.ArrayList(Candidate)) error{OutOfMemory}!void {
    const state = self.cast(State);
    // 每次 convert 前重置 arena：上一次候选的 text 已被调用方消费并释放。
    _ = state.arena.reset(.retain_capacity);

    // A reading whose last syllable is still being typed (`hewoz` on the way
    // to `hewozou`) matches nothing as a whole. Convert the readable prefix
    // and complete the missing syllable afterwards (`tailCompletion`): the
    // user is reaching for 和我走 / 和我在 / 和我做, not for a shorter 和我.
    // A lone initial (`z`, `zh`, `zho`) has no readable prefix at all: the
    // whole input is the syllable being typed, so its characters lead and the
    // words that start with it follow. `whole_initial` keeps the two cases
    // apart — for `hewoz` the `z` is a leftover, for `z` it is the reading.
    const raw_cut = partialPrefixLen(input) orelse input.len;
    // …but a reading that is itself a whole-word abbreviation must not be
    // split: `nh` is 你好, not 嗯 + `h` (the tail pass happily answered 嗯和
    // before this check). A syllable prefix is the opposite case — `zh` is a
    // digraph being typed, and 只会 as an "abbreviation" is the wrong answer —
    // which is why `whole_initial` is excluded from this rule.
    const abbrev_wins = raw_cut > 0 and raw_cut < input.len and state.abbrev.contains(input);
    const cut = if (abbrev_wins) input.len else raw_cut;
    const whole_initial = cut == 0;
    const reading = if (whole_initial) input else input[0..cut];
    const tail = if (whole_initial) input else input[cut..];

    const compact = Compact.build(reading);
    const n = compact.len;
    // Nothing but separators (or nothing at all): no reading, no candidates.
    if (n == 0) return;

    // The reading's abbreviation key: its initials when written in full
    // (`haochima` -> `hcma`), or itself when already an abbreviation (`hcma`).
    // A committed phrase matches the reading by this key, so learning it from
    // one spelling makes it lead under the other too.
    var input_abbrev_buf: [max_initials]u8 = undefined;
    const input_abbrev = abbrevKey(state, reading, &input_abbrev_buf);

    // Two facts about the reading decide the ranking:
    //
    //   single_syllable - the whole input is one legal syllable (`xian`, `wo`,
    //     `shi`). Single characters then get a large bonus, which is what puts
    //     先 ahead of 西安 and 我 ahead of 我们.
    //   typed_separator - the user typed `'` (`xi'an`). The bonus is removed so
    //     the multi-syllable word wins: 西安, not 先.
    const single_syllable = compact.bpos_len == 0 and
        state.syl_set.contains(compact.bytes[0..n]);
    const typed_separator = compact.bpos_len > 0;

    // Built-in entries plus user words, as one flat list. User words are
    // appended after the dictionary, so their indices stay >= segments.len.
    // Allocated from the arena, so rebuilding it on every keystroke costs
    // nothing.
    const all = try state.arena.allocator().alloc(Seg, state.segments.len + state.user.items.len);
    @memcpy(all[0..state.segments.len], state.segments);
    for (state.user.items, 0..) |w, idx| {
        var ini_buf: [max_initials]u8 = undefined;
        // Match the phrase against the reading by its canonical pinyin (derived
        // from the Chinese text), not the raw stored spelling. A phrase learned
        // under a mistyped or abbreviated reading (`hcma` for `好吃吗`) still
        // matches the reading the user types (`haochima` / `hcm` / `hcma`), so
        // committing it a few times actually makes it lead. Falls back to the
        // stored pinyin when a character is not in the dictionary.
        const canon = if (textCanonicalPinyin(state, w.text, state.arena.allocator())) |c|
            c
        else
            w.pinyin;
        const uw_abbrev = abbrevKey(state, canon, &ini_buf);
        const ini: []const u8 = try state.arena.allocator().dupe(u8, uw_abbrev);
        // The word's syllable count — what `segMatch` needs to decide whether a
        // separator inside the entry's span is legitimate.
        const uw_syl: usize = if (uw_abbrev.len == 0) 1 else uw_abbrev.len;
        // A word committed for this reading outranks everything. It matches the
        // reading two ways: exactly (the same spelling was typed), or by
        // abbreviation key (an abbrev `hcma` and a full `haochima` share the
        // key `hcma`). The same word met as a fragment of a longer reading
        // scores on the dictionary's own scale (see `user_word_bonus`).
        const whole = (segMatch(w.pinyin, uw_syl, &compact, n) == n) or
            (uw_abbrev.len > 0 and uw_abbrev.len == input_abbrev.len and
             std.mem.eql(u8, uw_abbrev, input_abbrev));
        const score = if (whole) userScore(w) else blk: {
            const syl: usize = if (uw_abbrev.len == 0) 1 else uw_abbrev.len;
            const commits = @min(@as(f32, @floatFromInt(w.count)), user_word_commit_cap);
            break :blk builtinScale(state.max_lf, syl) + user_word_bonus +
                commits * user_word_per_commit_scaled;
        };
        all[state.segments.len + idx] = .{
            .pinyin = w.pinyin,
            .text = w.text,
            .score = score,
            .initials = ini,
            .canon = canon,
        };
    }

    // ---- single-syllable shortcut ----
    //
    // When the whole reading is one legal syllable (`ke`, `wo`), the only
    // complete parse is a single segment covering the entire reading: every
    // homophone character is an independent one-step path. The beam search
    // is pure overhead here and its width is a hard cap on how many
    // homophones can surface — with `beam` at 24 the 93 characters of `ke`
    // could never show more than 24, which the user reported on 2026-10-31
    // as "连单个字词库都不完整". Direct lookup instead: the bucket index
    // already gives the contiguous range of entries with exactly this
    // pinyin, and user words are a linear scan. Both score exactly like the
    // DP would have (single characters earn `single_char_bonus`, a
    // whole-reading user word its own score), so the final sort orders the
    // mixed list as before.
    // Single-letter ambiguity prefix (e.g. "w", "m"): the letter is the initial
    // of many syllables but not a legal syllable itself. The DP below would only
    // surface it as a whole-reading abbreviation (a learned "我的" committed under
    // "w") and hide every character. A single keypress must still offer
    // characters, so list the most frequent characters of every syllable that
    // starts with this letter first; learned phrases that match the lone initial
    // are appended with no single-character bonus and therefore sink below them.
    if (n == 1 and !state.syl_set.contains(compact.bytes[0..n])) {
        const letter = compact.bytes[0];
        var col: usize = 0;
        while (col <= 25) : (col += 1) {
            var L: usize = 1;
            while (L <= max_seg_len) : (L += 1) {
                const rg = state.index[letter - 'a'][col][L];
                if (rg.start == no_range) continue;
                for (state.segments[rg.start..rg.end]) |seg| {
                    if (seg.initials.len != 1) continue; // one syllable == one character
                    var dup = false;
                    for (out.items) |cand| {
                        if (std.mem.eql(u8, cand.text, seg.text)) { dup = true; break; }
                    }
                    if (dup) continue;
                    try out.append(allocator, Candidate{
                        .text = seg.text,
                        .reading = reading,
                        .score = seg.score + single_char_bonus,
                        .kind = .word,
                    });
                }
            }
        }
        // Learned phrases whose initials match this lone letter, appended low.
        {
            var s: usize = state.segments.len;
            while (s < all.len) : (s += 1) {
                const seg = all[s];
                const spelled_this_word = segMatch(seg.canon, seg.initials.len, &compact, n) == n;
                const hit = (seg.initials.len == 1 and segMatch(seg.pinyin, seg.initials.len, &compact, n) == n) or
                    (seg.initials.len > 0 and seg.initials.len == input_abbrev.len and
                        std.mem.eql(u8, seg.initials, input_abbrev) and spelled_this_word);
                if (!hit) continue;
                var dup = false;
                for (out.items) |cand| {
                    if (std.mem.eql(u8, cand.text, seg.text)) { dup = true; break; }
                }
                if (dup) continue;
                try out.append(allocator, Candidate{
                    .text = seg.text,
                    .reading = reading,
                    .score = seg.score, // no bonus -> below the characters
                    .kind = .word,
                    .user_word = true,
                });
            }
        }
    } else if (single_syllable) {
        const c1 = compact.bytes[0];
        var col: usize = 0;
        if (n >= 2) col = compact.bytes[1] - 'a' + 1;
        const r = state.index[c1 - 'a'][col][n];
        for (state.segments[r.start..r.end]) |seg| {
            if (segMatch(seg.pinyin, seg.initials.len, &compact, n) == 0) continue;
            // A one-syllable reading only accepts one-syllable entries. The
            // dictionary stores multi-syllable words under their concatenated
            // spelling too (`西安` is `xian`, initials `xa`), and those belong
            // to the `xi'an` reading: letting them in here made `xian` offer
            // 西安, which the DP never did (the bonus is only for one-syllable
            // segments, so they sank below the beam). Same rule, applied
            // directly instead of relying on a beam to cut them off.
            if (seg.initials.len > 1) continue;
            var dup = false;
            for (out.items) |cand| {
                if (std.mem.eql(u8, cand.text, seg.text)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            try out.append(allocator, Candidate{
                .text = seg.text,
                .reading = reading,
                .score = seg.score + single_char_bonus,
                .kind = .word,
            });
        }
        var s: usize = state.segments.len;
        while (s < all.len) : (s += 1) {
            const seg = all[s];
            const spelled_this_word = segMatch(seg.canon, seg.initials.len, &compact, n) == n;
            const hit = (segMatch(seg.pinyin, seg.initials.len, &compact, n) == n) or
                (seg.initials.len > 0 and seg.initials.len == input_abbrev.len and
                    std.mem.eql(u8, seg.initials, input_abbrev) and spelled_this_word);
            if (!hit) continue;
            // A learned word must be able to overtake the built-in entry with
            // the same text (`xian` committed as 西安 has to lead, and the
            // dictionary already offers 西安). Skipping on a text match threw
            // the learned score away and left the lower built-in one in place.
            var replaced = false;
            for (out.items) |*cand| {
                if (std.mem.eql(u8, cand.text, seg.text)) {
                    if (cand.score < seg.score) cand.score = seg.score;
                    // The user committed this text for this reading, so the
                    // entry is deletable with Shift+digit even though the
                    // dictionary also knows the word.
                    cand.user_word = true;
                    replaced = true;
                    break;
                }
            }
            if (replaced) continue;
            try out.append(allocator, Candidate{
                .text = seg.text,
                .reading = reading,
                .score = seg.score,
                .kind = .word,
                .user_word = true,
            });
        }
    } else {
    // ---- k-best DP over the compact reading ----
    const rows = n + 1;
    const best = try allocator.alloc([beam]f32, rows);
    defer allocator.free(best);
    const back = try allocator.alloc([beam]i32, rows);
    defer allocator.free(back);
    const from = try allocator.alloc([beam]u16, rows);
    defer allocator.free(from);
    for (best) |*row| row.* = @splat(neg_inf);
    for (back) |*row| row.* = @splat(-1);
    for (from) |*row| row.* = @splat(0);
    best[0][0] = 0;

    // Exact-syllable reachability: `reach[i]` is true when position `i` can be
    // reached from 0 using only real-syllable dictionary segments (no
    // abbreviation). `reach[n]` (spelled_ok) tells us the whole reading spells
    // out, so abbreviation matches can be down-ranked (shuangzi -> 双子, not the
    // sz abbreviation 设置). Computed up front so step 3 can use it.
    var reach = try allocator.alloc(bool, rows);
    defer allocator.free(reach);
    for (reach) |*r| r.* = false;
    reach[0] = true;
    {
        var ii: usize = 1;
        while (ii <= n) : (ii += 1) {
            var L: usize = 1;
            while (L <= max_seg_len and L <= ii) : (L += 1) {
                const start = ii - L;
                const c1 = compact.bytes[start];
                if (c1 < 'a' or c1 > 'z') continue;
                var col2: usize = 0;
                if (L >= 2) {
                    const c2 = compact.bytes[start + 1];
                    if (c2 < 'a' or c2 > 'z') continue;
                    col2 = c2 - 'a' + 1;
                }
                const rg = state.index[c1 - 'a'][col2][L];
                if (rg.start == no_range) continue;
                for (state.segments[rg.start..rg.end]) |seg| {
                    if (segMatch(seg.pinyin, seg.initials.len, &compact, ii) != 0 and reach[start]) {
                        reach[ii] = true;
                        break;
                    }
                }
            }
        }
    }
    const spelled_ok = reach[n];

    var i: usize = 1;
    while (i <= n) : (i += 1) {
        // (1) Exact pinyin, through the bucket index. Without the index this
        //     loop would run segMatch over all 74k entries at every position.
        var L: usize = 1;
        while (L <= max_seg_len and L <= i) : (L += 1) {
            const start = i - L;
            const c1 = compact.bytes[start];
            if (c1 < 'a' or c1 > 'z') continue;
            var col: usize = 0;
            if (L >= 2) {
                const c2 = compact.bytes[start + 1];
                if (c2 < 'a' or c2 > 'z') continue;
                col = c2 - 'a' + 1;
            }
            const r = state.index[c1 - 'a'][col][L];
            if (r.start == no_range) continue;
            const lo: usize = r.start;
            const hi: usize = r.end;
            for (state.segments[lo..hi], lo..) |seg, s| {
                if (segMatch(seg.pinyin, seg.initials.len, &compact, i) == 0) continue;
                var add = seg.score - split_penalty;
                // The single-character bonus only makes sense for a segment that
                // covers the *entire* reading (i.e. the reading is one syllable
                // and this is that syllable, or the user typed a separator and a
                // multi-syllable word spans the whole thing). A fragment such as
                // 西 inside `xian` must not get it, or 西啊嗯 would outrank 先.
                if (seg.initials.len <= 1 and L == i) {
                    if (single_syllable) add += single_char_bonus;
                    if (typed_separator) add -= single_char_bonus;
                }
                relax(best, back, from, i, L, add, i == n and L == n, s);
            }
        }

        // (2) User words. There are dozens, not tens of thousands, so a linear
        //     scan beats keeping an index in sync with a table the user edits
        //     at runtime.
        var s: usize = state.segments.len;
        while (s < all.len) : (s += 1) {
            const seg = all[s];
            const consumed = segMatch(seg.pinyin, seg.initials.len, &compact, i);
            if (consumed > 0) {
                relax(best, back, from, i, consumed, seg.score - split_penalty, consumed == n, s);
                continue;
            }
            // Whole-reading match by abbreviation key: a phrase the user
            // committed for this syllable pattern must surface whether they
            // typed it abbreviated or in full. `hcma` (learned from the
            // abbreviation) and `haochima` (typed in full) share the key
            // `hcma`, so either spelling reaches the phrase.
            // Only user words need this whole-reading abbreviation match: a phrase
            // the user committed must surface under whatever spelling they typed
            // (e.g. `hcma` and `haochima` share the key `hcma`). Built-in entries
            // are already reached through step 1 (exact pinyin) and step 3
            // (abbreviation), so letting them in here would match by initials alone
            // and, for a fully-spelled reading, wrongly surface e.g. 设置 (sz) for
            // shuangzi (sz) — a complete spelling is never an abbreviation.
            //
            // For user words the initials key still over-reaches: `设置` learned
            // under `sz` must not hijack the full spelling `shuangzi` (which spells
            // 双子). So the initials match is honoured only when the reading does
            // NOT spell out as real syllables (a genuine abbreviation like `sz`),
            // or when it spells exactly this phrase's canonical pinyin
            // (`haochima` for 好吃吗). A mistyped abbreviation stored under one key
            // still leads when the correct full spelling is typed; an unrelated
            // full spelling that merely shares initials does not.
            const spelled_this_word = segMatch(seg.canon, seg.initials.len, &compact, n) == n;
            if (s >= state.segments.len and i == n and seg.initials.len > 0 and seg.initials.len == input_abbrev.len and
                std.mem.eql(u8, seg.initials, input_abbrev) and
                (!spelled_ok or spelled_this_word))
            {
                relax(best, back, from, i, n, seg.score - split_penalty, true, s);
            }
        }

        // (3) 简拼 / 混拼: the span [j, i) is some entry's syllable initials.
        //     `nh` hits 你好; `ws` hits 我 and 是 as two one-letter transfers
        //     that the DP then combines into 我是; `wshi` mixes a one-letter
        //     `w` with a full `shi`. This is the whole abbreviation feature and
        //     it costs one hash lookup per start position.
        //
        //     Skipped entirely when the reading already spells out as real
        //     syllables: a *complete* spelling is never an abbreviation. Reading
        //     `shuangzi` as the `sz` initials would surface 设置 (she zhi) and
        //     bury the spelled word 双子 — so once `spelled_ok` holds we only
        //     ever offer the spelled parse, exactly like every mainstream IME.
        // Whole-reading abbreviation gate. A reading that is neither a real
        // spelling (`spelled_ok`) nor the initials of any built-in word is not
        // an abbreviation at all — `asdf` is nobody's 简拼. Running the
        // abbreviation DP on it stitches single letters into garbage
        // (asdf -> 啊所豆腐). Only genuine whole-word initials (`nh`, `ws`,
        // `wsm`, `sz`) may enter the DP; anything else falls through to the
        // prefix pass and, failing that, to the raw reading the adapter shows
        // and commits verbatim.
        //
        // `whole_initial` is the other exclusion: `zh` is a syllable still
        // being typed, not the initials of 只会. Letting the abbreviation DP
        // run there gave 只会 a ~8000-point exact-abbreviation bonus and buried
        // the characters the user is actually spelling (reported 2026-11-01
        // together with the lone `z`). `ws`, `nh`, `sz` are not syllable
        // prefixes, so the abbreviation feature is untouched.
        const whole_abbrev_ok = blk: {
            // A reading the user punctuated with `'` is an explicit syllable
            // sequence: every chunk is deliberate, so the abbreviation DP may
            // run chunk by chunk (`w'a'n'` = w|a|n = 我|爱|你). The key/syllable
            // alignment in the loop below keeps the chunks honest. Without
            // separators the gate stays strict — `asdf` is nobody's 简拼.
            if (separatorInside(&compact, 0, n)) break :blk true;
            if (n > max_initials) break :blk false;
            break :blk state.abbrev.contains(compact.bytes[0..n]);
        };
        if (!spelled_ok and whole_abbrev_ok and !whole_initial) {
            const has_sep = compact.bpos_len > 0;
            var j: usize = 0;
            while (j < i) : (j += 1) {
                const key = compact.bytes[j..i];
                if (key.len > max_initials) continue;
                // A bare single letter would drag in every word starting with it.
                // It only earns its keep as one syllable of a longer abbreviation
                // — or when the user separated it themselves (`w'a'n'`).
                if (key.len == 1 and n < 2 and !has_sep) continue;
                // A typed `'` is a syllable boundary the user asserted, so the
                // key must abbreviate exactly that many syllables: `w'a'n'`
                // spells `wan` as THREE syllables, which is 我爱你 (wo-ai-ni)
                // and not the one-syllable 万. Without separators the count is
                // unknown and any width is allowed, as before (`nh` -> 你好).
                const chunks = 1 + countSeparators(&compact, j, i);
                const list = state.abbrev.get(key) orelse continue;
                for (list) |si| {
                    const seg = state.segments[si];
                    if (has_sep and chunks != seg.initials.len) continue;
                    const factor = if (seg.initials.len == key.len) abbrev_exact else abbrev_mixed;
                    // A single-letter abbreviation step is a weak, low-signal guess:
                    // down-rank it so real multi-character words lead.
                    const single_adj = if (key.len == 1) abbrev_single_penalty else 0;
                    relax(best, back, from, i, key.len, seg.abbrev_score * factor - split_penalty - abbrev_penalty - single_adj, i == n and key.len == n, si);
                }
            }
        }
    }

    // ---- enumerate complete paths, best first ----
    //
    // Each table node (i, k) has exactly one parent, so walking the chains
    // from every (n, k) with a score-ordered heap yields paths in descending
    // score order. Every complete path is a candidate sentence; homophones
    // (shi -> 是/时/十/...) are exactly the single-segment paths a plain
    // Viterbi would have thrown away.
    var heap = PathHeap{};
    var k: usize = 0;
    while (k < beam) : (k += 1) {
        if (best[n][k] == neg_inf) break;
        // Every step paid `split_penalty`, including the first one, which had
        // nothing to penalise. Give it back so the numbers here are comparable
        // with the candidate scores the prefix pass produces.
        heap.push(.{ .score = best[n][k] + split_penalty, .i = n, .k = @intCast(k) });
    }

    var segs: [max_reading]usize = undefined;
    var pops: usize = 0;
    var emitted: usize = 0;
    while (heap.len > 0 and pops < max_pops) : (pops += 1) {
        const node = heap.pop();
        if (node.i == 0) continue; // the empty path (n == 0)
        // Only complete parses - those that cover the whole reading - are real
        // candidates. Emitting a partial parse (the `ni` inside a `nih` reading)
        // as if the user had finished buried the word they were reaching for.
        // Once we drop below n every remaining heap node is a prefix, so this
        // also keeps the enumeration bounded.
        if (node.i != n) continue;

        // `from` packs (consumed compact characters << rank_bits) | parent
        // rank. See `rank_bits`: six bits keep the rank intact for a beam of
        // up to 64, where the old four-bit field wrapped.
        const link = from[node.i][node.k];
        const consumed: usize = link >> rank_bits;
        const parent_k: u8 = @intCast(link & rank_mask);
        const parent = Node{
            .score = best[node.i - consumed][parent_k] + split_penalty,
            .i = node.i - consumed,
            .k = parent_k,
        };

        // Reconstruct the path: segments in reverse, then build the text.
        var count: usize = 0;
        var pos_i = node.i;
        var pos_k = node.k;
        while (pos_i > 0) {
            const si: usize = @intCast(back[pos_i][pos_k]);
            segs[count] = si;
            count += 1;
            const step = from[pos_i][pos_k];
            pos_i -= step >> rank_bits;
            pos_k = @intCast(step & rank_mask);
        }

        if (emitted < max_sentences) {
            var total: usize = 0;
            var idx = count;
            while (idx > 0) {
                idx -= 1;
                total += all[segs[idx]].text.len;
            }
            const text_buf = try state.arena.allocator().alloc(u8, total);
            var off: usize = 0;
            idx = count;
            while (idx > 0) {
                idx -= 1;
                const seg = all[segs[idx]];
                @memcpy(text_buf[off .. off + seg.text.len], seg.text);
                off += seg.text.len;
            }
            var dup = false;
            for (out.items) |c| {
                if (std.mem.eql(u8, c.text, text_buf)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                const kind: CandidateKind = if (count == 1) .word else .sentence;
                // A single segment that came from the user dictionary (its
                // index is past the built-in entries) is deletable with
                // Shift+digit. A sentence stitched together from several
                // segments is not: there is no one entry to remove.
                const from_user = count == 1 and segs[0] >= state.segments.len;
                // The big bonus belongs to a reading that resolves to a single
                // word/syllable. A multi-segment sentence that merely happens to
                // span the whole input (e.g. 你好好 for the prefix `nih`) must not
                // get it, or it would outrank the actual word 你好 offered as a
                // completion.
                // The single-word bonus is already folded into `node.score`
                // (the whole-reading single segment got it in `relax`), so we
                // do not add it again here. `count == 1` still marks the
                // candidate as a word for display.
                try out.append(allocator, Candidate{
                    .text = text_buf,
                    .reading = reading,
                    .score = node.score,
                    .kind = kind,
                    .user_word = from_user,
                });
                emitted += 1;
            }
        }

        heap.push(parent);
    }
    }

    // ---- 前缀匹配：以最后一个音节块开头的词条 ----
    //
    // 没有这一步，输入 n / ni / nih 时一个候选都没有（词库只做整串匹配），
    // 而输入法在拼写过程中大部分时间都处于「还没拼完」的状态 —— 候选窗
    // 就一直是空的。覆盖比例越高的词条排得越前（nih -> 你好 优于 nihao 的
    // 其他长词）。有 `'` 时用最后一个音节块做键：xi'an 之后补全 an 的词。
    //
    // 例外：整串都是单字母块（w'a'n'、a'w）时跳过 —— 那是用户手写的简拼，
    // 用最后一个字母做前缀补全只会把「那个 / 你们」这类词压在前面，把他拼的
    // 三个字挤到看不见的位置。
    const abbrev_only = compact.bpos_len > 0 and allChunksSingle(&compact);
    const key = compact.bytes[compact.last_chunk..n];
    if (!abbrev_only and key.len > 0 and key[0] >= 'a' and key[0] <= 'z') {
        const r = state.by1[key[0] - 'a'];
        if (r.start != no_range) {
            const lo: usize = r.start;
            const hi: usize = r.end;
            // Collect every prefix match, rank them, then keep only the best
            // `max_prefix_candidates`. Appending in dictionary order and capping
            // the running total let shorter-but-rarer words (nih.. length 3-4)
            // fill every slot before the common word the user is reaching for
            // (你好, nihao) was ever seen - the file is sorted by length before
            // frequency. Only the built-in dictionary: user words are learned
            // from whatever the user happened to type, and letting them complete
            // by prefix is how a stray `wshi -> 我的是` outranks a real
            // abbreviation.
            var comps = std.ArrayList(Candidate).empty;
            for (state.segments[lo..hi]) |seg| {
                if (seg.pinyin.len <= key.len) continue;
                if (!std.mem.startsWith(u8, seg.pinyin, key)) continue;
                var dup = false;
                for (out.items) |c| {
                    if (std.mem.eql(u8, c.text, seg.text)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                // Rank by frequency, not by the length-inflated `score`: a word's
                // base score grows with its syllable count (word_per_syl), so a
                // raw comparison always favours longer entries. Stripping that
                // term leaves the log-frequency, which is the real predictor of
                // what the user means - 你好 (freq 332k) then leads `nih`, ahead
                // of both 拟合 (shorter) and 你会发现 (longer). A small cover
                // term only breaks ties toward the more complete word.
                const syll: f32 = @floatFromInt(seg.initials.len);
                const cover = @as(f32, @floatFromInt(key.len)) / @as(f32, @floatFromInt(seg.pinyin.len));
                const priority = state.abbrev_priority.get(seg.text) orelse 0;
                try comps.append(state.arena.allocator(), Candidate{
                    .text = seg.text,
                    .reading = reading,
                    .score = (seg.score - word_per_syl * syll) + cover * 2.0 + priority,
                    .kind = .completion,
                });
            }
            std.sort.block(Candidate, comps.items, {}, higherScore);
            const keep = @min(comps.items.len, max_prefix_candidates);
            for (comps.items[0..keep]) |c| try out.append(allocator, c);
        }
    }

    // ---- 半截音节：补全还没拼完的那个音节 ----
    //
    // `hewoz` 的 `z` 还在输入中，整串匹配不到任何词条，前缀补全也只认「以
    // hewoz 开头」的词条 —— 而 和我走 / 和我在 / 和我做 都是「和我 + 走」这类
    // 组合，词库里根本没有 hewoz* 开头的行。所以这里换个方向：拿前缀最好
    // 的那个词，去接上 `z` 可能长成的每个音节的常用字。
    if (tail.len > 0) try tailCompletion(state, allocator, out, tail, reading, whole_initial);

    std.sort.block(Candidate, out.items, {}, higherScore);
}

/// One syllable the half-typed tail can still become, with the character a
/// reader is most likely to mean by it.
const TailChar = struct {
    /// The syllable itself (`zou`, `zai`).
    syl: []const u8,
    /// Its most frequent single character (走, 在).
    text: []const u8,
    score: f32,
};

fn tailCharHigher(_: void, a: TailChar, b: TailChar) bool {
    return a.score > b.score;
}

/// The likeliest single character of every syllable `tail` can still become,
/// best first, capped at `max_tail_candidates`.
///
/// `z` expands to za/zai/zan/zang/zao/ze/zei/zen/zeng/zha/... — a whole page
/// of possibilities. Only the character each syllable is most likely to be
/// matters here: the point is to show where the word can go, not to enumerate
/// the dictionary.
fn collectTailChars(state: *State, tail: []const u8, buf: *[max_tail_syllables]TailChar) usize {
    var n: usize = 0;
    for (syllables.all) |s| {
        if (s.len <= tail.len) continue;
        if (!std.mem.startsWith(u8, s, tail)) continue;
        const c1 = s[0];
        if (c1 < 'a' or c1 > 'z') continue;
        var col: usize = 0;
        if (s.len >= 2) {
            const c2 = s[1];
            if (c2 < 'a' or c2 > 'z') continue;
            col = c2 - 'a' + 1;
        }
        const r = state.index[c1 - 'a'][col][s.len];
        if (r.start == no_range) continue;
        var best: ?Seg = null;
        for (state.segments[r.start..r.end]) |seg| {
            // One-syllable entries only. The dictionary also stores
            // multi-syllable words under their concatenated spelling (西安 is
            // `xian`), and those are not this syllable.
            if (seg.initials.len > 1) continue;
            if (!std.mem.eql(u8, seg.pinyin, s)) continue;
            if (best == null or seg.score > best.?.score) best = seg;
        }
        const b = best orelse continue;
        if (n >= buf.len) break;
        buf[n] = .{ .syl = s, .text = b.text, .score = b.score };
        n += 1;
    }
    std.sort.block(TailChar, buf[0..n], {}, tailCharHigher);
    return @min(n, max_tail_candidates);
}

/// Best dictionary entry spelled exactly `key` (`nihao`), or null.
fn exactEntry(state: *State, key: []const u8) ?Seg {
    if (key.len == 0 or key.len > max_seg_len) return null;
    const c1 = key[0];
    if (c1 < 'a' or c1 > 'z') return null;
    var col: usize = 0;
    if (key.len >= 2) {
        const c2 = key[1];
        if (c2 < 'a' or c2 > 'z') return null;
        col = c2 - 'a' + 1;
    }
    const r = state.index[c1 - 'a'][col][key.len];
    if (r.start == no_range) return null;
    var best: ?Seg = null;
    for (state.segments[r.start..r.end]) |seg| {
        if (!std.mem.eql(u8, seg.pinyin, key)) continue;
        if (best == null or seg.score > best.?.score) best = seg;
    }
    return best;
}

/// Extend the reading with every syllable the half-typed tail can become.
///
/// `hewoz` answers 和我 from the prefix pass, but what the user is spelling is
/// 和我走 / 和我在 / 和我做 — words the dictionary does not contain, because
/// they are 和我 plus one character. Two tiers, because the evidence differs:
///
///   1. A word spelled exactly `reading + syllable` — `ni` + `hao` = 你好.
///      That is a real dictionary word and it leads.
///   2. No such word — compose the prefix's best word with the syllable's
///      likeliest character: `hewo` + `zou` = 和我走.
///
/// Both carry `tail_done`: their text already contains the syllable, so the
/// adapter must not append the tail again on commit.
fn tailCompletion(
    state: *State,
    allocator: Allocator,
    out: *std.ArrayList(Candidate),
    tail: []const u8,
    reading: []const u8,
    whole_initial: bool,
) error{OutOfMemory}!void {
    if (tail.len == 0) return;
    if (whole_initial) {
        // Every candidate already offered was spelled from this very input
        // (自己 for `z`), so all of them consumed it: nothing to put back.
        for (out.items) |*c| c.tail_done = true;
    } else if (out.items.len == 0) return;

    // Tier 2's seed: the best complete word among the prefix's candidates —
    // what the user has typed so far. A longer phrase (和我一样) is skipped:
    // adding one more character to it produces something nobody typed. There
    // is no seed for a whole initial: 自己 is already a completion of `z`, and
    // appending another character to it would be nonsense.
    var seed: ?Candidate = null;
    if (!whole_initial) {
        for (out.items) |c| {
            if (c.kind != .word) continue;
            if (c.text.len > max_tail_seed_bytes) continue;
            seed = c;
            break;
        }
    }

    var chars: [max_tail_syllables]TailChar = undefined;
    const count = collectTailChars(state, tail, &chars);
    var key_buf: [max_reading]u8 = undefined;
    const plain = std.mem.indexOfScalar(u8, reading, '\'') == null;

    for (chars[0..count]) |tc| {
        var text: []const u8 = undefined;
        var score: f32 = 0;
        if (whole_initial) {
            // `z` alone: the candidate *is* the syllable's character, and the
            // most frequent syllable comes first (在 before 做 before 走).
            text = tc.text;
            score = tc.score + tail_exact_bonus;
        } else {
            // Tier 1: the whole spelling is a dictionary word.
            var hit: ?Seg = null;
            if (plain) {
                if (std.fmt.bufPrint(&key_buf, "{s}{s}", .{ reading, tc.syl })) |key| {
                    hit = exactEntry(state, key);
                } else |_| {}
            }
            if (hit) |seg| {
                text = seg.text;
                // Same hot-phrase bonus the abbreviation pass uses: 你好 and
                // 你会 are both spelled `nih*` and both sit in the dictionary
                // at almost the same frequency, so nothing else separates them.
                score = seg.score + tail_exact_bonus + (state.abbrev_priority.get(seg.text) orelse 0);
            } else {
                const base = seed orelse continue;
                const composed = try state.arena.allocator().alloc(u8, base.text.len + tc.text.len);
                @memcpy(composed[0..base.text.len], base.text);
                @memcpy(composed[base.text.len..], tc.text);
                text = composed;
                score = base.score + tc.score * tail_char_weight;
            }
        }

        // Already offered (the prefix pass found the same word): raise its
        // score instead of adding a duplicate, and record that it consumes
        // the tail.
        var merged = false;
        for (out.items) |*c| {
            if (std.mem.eql(u8, c.text, text)) {
                if (c.score < score) c.score = score;
                c.tail_done = true;
                merged = true;
                break;
            }
        }
        if (merged) continue;
        try out.append(allocator, Candidate{
            .text = text,
            .reading = reading,
            .score = score,
            .kind = .word,
            .tail_done = true,
        });
    }
}

/// The letters of `reading` the engine could not read yet, or null when there
/// are none — the same decision `convert` makes, so the adapter appends
/// exactly the letters the candidates left out.
///
/// Lives here rather than in the engine because the answer needs the
/// dictionary's abbreviation table: `nh` looks like `n` + half a syllable, but
/// it is the whole-word abbreviation of 你好 and must not be split.
pub fn tailFor(self: *Converter, reading: []const u8) ?[]const u8 {
    const state = self.cast(State);
    const cut = partialPrefixLen(reading) orelse return null;
    // Zero means the input *is* the syllable (`z`): every candidate consumes
    // it, so there is nothing to put back.
    if (cut == 0 or cut >= reading.len) return null;
    if (state.abbrev.contains(reading)) return null;
    return reading[cut..];
}

/// Byte length of the first syllable in `reading`, or 0 when there is nothing
/// to split — a single-syllable reading (`he`, `xian`) or one that starts with
/// no syllable at all.
///
/// 逐音节选字 needs this split point: `hebi` → 2, so the adapter can convert
/// `he` alone, let the user pick 和, and move on to `bi`. Only the engine has
/// the syllable table, hence the round trip.
pub fn firstSyllableLen(reading: []const u8) usize {
    if (reading.len == 0) return 0;
    // A hand-typed `'` is a boundary the user asserted: the first syllable
    // ends there whatever the table says.
    var end: usize = 0;
    while (end < reading.len and reading[end] != '\'') : (end += 1) {}
    if (end == 0) return 0;
    // A separator the user typed asserts the boundary: the leading chunk is
    // the first syllable even when it is only a bare initial (`w` in `w'a'ni`
    // = wo-ai-ni), so 逐音节选字 can start from the front instead of being
    // disabled because that single letter is not a table syllable.
    if (end < reading.len) return end;
    // No separator: take the longest leading syllable. A syllable that is the
    // whole reading leaves nothing to convert next.
    var take: usize = @min(max_syllable_len, end);
    while (take > 0) : (take -= 1) {
        if (!isSyllable(reading[0..take])) continue;
        return if (take >= reading.len) 0 else take;
    }
    return 0;
}

fn destroy(self: *Converter) void {
    const state = self.cast(State);
    state.deinit();
    self.allocator.destroy(state);
    self.allocator.destroy(self);
}

const vtable = &Converter.VTable{ .convert = convert, .destroy = destroy, .learn_choice = learnChoice };

// ---------------------------------------------------------------------------
// Dictionary loading
// ---------------------------------------------------------------------------

/// Score for one dictionary row.
///
/// The shape is chosen so a word beats the characters it would otherwise be
/// split into: a two-syllable entry scores ~160 while two characters score at
/// most 72 each, so 你好 wins over 你+号. Within a syllable count the real
/// frequency from jieba decides, which is why 是 leads the `shi` list instead of
/// 尸 (the lowest code point in the block).
fn entryScore(syllable_count: usize, lf: f32) f32 {
    if (syllable_count <= 1) return single_base + lf * single_freq_weight;
    return word_base +
        word_per_syl * @as(f32, @floatFromInt(syllable_count)) +
        lf * word_freq_weight;
}

/// Fill every bucket with the "absent" sentinel.
///
/// Written with explicit indices rather than `for (idx)`: iterating a pointer
/// does not walk the array it points at, so the earlier version silently left
/// the whole table as `undefined` memory. The symptom was spectacular - `nih`
/// matched 是 because a garbage range pointed into the shi block.
fn emptyIndex(idx: *Index) void {
    for (0..idx.len) |a| {
        for (0..idx[a].len) |b| {
            for (0..idx[a][b].len) |c| {
                idx[a][b][c] = .{};
            }
        }
    }
}

/// Parse the embedded dictionary. `pinyin` and `text` are slices into
/// `dict_bytes` (read-only, lives for the whole process), so loading is one
/// pass with no per-entry allocation - 74k duplications would cost more than
/// the whole startup budget.
fn loadDictionary(state: *State) !void {
    const alloc = state.allocator;
    var list = std.ArrayList(Seg).empty;
    errdefer list.deinit(alloc);

    var lines = std.mem.splitScalar(u8, dict_bytes, '\n');
    var max_lf: f32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const py = fields.next() orelse continue;
        const text = fields.next() orelse continue;
        const freq_s = fields.next() orelse continue;
        const ini = fields.next() orelse "";
        if (py.len == 0 or text.len == 0) continue;
        const freq = std.fmt.parseInt(u32, freq_s, 10) catch 0;
        // The initials length is the syllable count, which is what the score
        // wants. A row with no initials is a generator bug, not a runtime
        // condition worth failing over: treat it as one syllable.
        const syl: usize = if (ini.len == 0) 1 else ini.len;
        const lf = @log10(@as(f32, @floatFromInt(freq)) + 1.0);
        if (lf > max_lf) max_lf = lf;
        // First reading wins for a given text - good enough for learning, which
        // only needs the canonical spelling to match against.
        if (!state.text_index.contains(text)) {
            try state.text_index.put(alloc, text, py);
        }
        try list.append(alloc, .{
            .pinyin = py,
            .text = text,
            .score = entryScore(syl, lf),
            .initials = ini,
        });
    }
    state.max_lf = max_lf;

    // Abbreviation score: the entry's own score, plus a hot-phrase bonus where
    // one applies. Anchoring to `score` (rather than an inflated figure) is what
    // keeps abbreviation paths from outscoring - and thus crowding out of the DP
    // beam - an exact match of the same reading.
    for (list.items) |*seg| {
        seg.abbrev_score = seg.score + (state.abbrev_priority.get(seg.text) orelse 0);
    }

    state.segments = try list.toOwnedSlice(alloc);
}

fn loadSyllables(state: *State) !void {
    for (syllables.all) |s| {
        try state.syl_set.put(state.allocator, s, {});
    }
}

/// Walk the (already sorted) array once and record where each bucket starts and
/// ends. `end` is written on every hit, so a bucket ends up as a half-open run.
fn buildIndex(idx: *Index, segs: []const Seg) void {
    emptyIndex(idx);
    for (segs, 0..) |seg, i| {
        const l = compactLen(seg.pinyin);
        if (l == 0 or l > max_seg_len) continue;
        const c1 = seg.pinyin[0];
        if (c1 < 'a' or c1 > 'z') continue;
        var col: usize = 0;
        if (l >= 2) {
            const c2 = seg.pinyin[1];
            if (c2 < 'a' or c2 > 'z') continue;
            col = c2 - 'a' + 1;
        }
        const r = &idx[c1 - 'a'][col][l];
        if (r.start == no_range) r.start = @intCast(i);
        r.end = @intCast(i + 1);
    }
}

fn buildBy1(segs: []const Seg) [26]Range {
    var out: [26]Range = @splat(.{});
    for (segs, 0..) |seg, i| {
        if (seg.pinyin.len == 0) continue;
        const c1 = seg.pinyin[0];
        if (c1 < 'a' or c1 > 'z') continue;
        const r = &out[c1 - 'a'];
        if (r.start == no_range) r.start = @intCast(i);
        r.end = @intCast(i + 1);
    }
    return out;
}

/// How many entries an abbreviation key keeps. One-letter keys get a much
/// smaller cap: `s` alone would otherwise drag in every s-word and drown the
/// real candidates once the DP combines it with a neighbour.
const abbrev_cap_multi: usize = 12;
const abbrev_cap_single: usize = 3;

/// Build the 简拼 table: initials -> best entries. Sorted by score, because the
/// file is ordered by pinyin, not by frequency - without the sort the `s` key
/// would hand back 撒/洒/萨 (the first sa* entries) instead of 是.
fn buildAbbrev(state: *State) !void {
    const alloc = state.allocator;
    var lists = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(alloc);
    defer {
        var it = lists.valueIterator();
        while (it.next()) |l| l.deinit(alloc);
        lists.deinit();
    }

    for (state.segments, 0..) |seg, i| {
        if (seg.initials.len == 0 or seg.initials.len > max_initials) continue;
        const gop = try lists.getOrPut(seg.initials);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(alloc, @intCast(i));
    }

    var it = lists.iterator();
    while (it.next()) |kv| {
        const items = kv.value_ptr.items;
        const segs = state.segments;
        std.sort.block(u32, items, segs, struct {
            fn lt(context: []const Seg, a: u32, b: u32) bool {
                return context[a].abbrev_score > context[b].abbrev_score;
            }
        }.lt);
        const cap = if (kv.key_ptr.len == 1) abbrev_cap_single else abbrev_cap_multi;
        const take = @min(items.len, cap);
        const owned = try alloc.alloc(u32, take);
        @memcpy(owned, items[0..take]);
        try state.abbrev.put(alloc, kv.key_ptr.*, owned);
    }
}

/// Split `py` into syllables and write the first letter of each into `out`.
/// Returns the syllable count, or null when some part is not a legal syllable.
///
/// Only used for user-dictionary entries: their pinyin arrives as raw
/// keystrokes with no boundaries. `woshi` splits (wo|shi); `wshi` does not,
/// because `w` alone is not a syllable - which is exactly how a stray
/// abbreviation gets rejected instead of being learned as a word.
fn initialsOf(state: *const State, py: []const u8, out: *[max_initials]u8) ?u8 {
    var pos: usize = 0;
    var count: u8 = 0;
    while (pos < py.len) {
        if (count >= max_initials) return null;
        var take: usize = @min(max_syllable_len, py.len - pos);
        var found: usize = 0;
        while (take > 0) : (take -= 1) {
            if (state.syl_set.contains(py[pos .. pos + take])) {
                found = take;
                break;
            }
        }
        if (found == 0) return null;
        out[count] = py[pos];
        count += 1;
        pos += found;
    }
    return if (count == 0) null else count;
}

/// The "abbreviation key" of a pinyin string: the first letter of every
/// syllable when the string is full pinyin (`haochima` -> `hcma`), or the
/// string verbatim when it is already a bare-initial abbreviation (`hcma` ->
/// `hcma`). Used to match user words against the reading whatever spelling the
/// user typed - a phrase learned from the abbreviation must still lead when the
/// same reading is typed in full.
fn abbrevKey(state: *const State, py: []const u8, out: *[max_initials]u8) []const u8 {
    if (initialsOf(state, py, out)) |cnt| return out[0..cnt];
    const k = @min(py.len, out.len);
    @memcpy(out[0..k], py[0..k]);
    return out[0..k];
}

/// The canonical pinyin of a committed Chinese phrase: the dictionary reading
/// when the phrase is a single entry (`西安` -> `xi'an`), otherwise the
/// per-character pinyin concatenated (`好吃吗` -> `haochima`). This is what lets
/// a user word learned under a mistyped or abbreviated reading (e.g. `hcma` for
/// `好吃吗`) still match the reading the user actually types. Returns null when
/// some character is not in the dictionary, so the caller can fall back to the
/// stored pinyin unchanged.
fn textCanonicalPinyin(state: *const State, text: []const u8, alloc: Allocator) ?[]const u8 {
    if (state.text_index.get(text)) |py| return py;
    var buf: [max_reading]u8 = undefined;
    var pos: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c0 = text[i];
        const clen: usize = if (c0 < 0x80) 1 else if (c0 < 0xE0) 2 else if (c0 < 0xF0) 3 else 4;
        if (i + clen > text.len) return null;
        const ch = text[i .. i + clen];
        const py = state.text_index.get(ch) orelse return null;
        if (pos + py.len > buf.len) return null;
        @memcpy(buf[pos .. pos + py.len], py);
        pos += py.len;
        i += clen;
    }
    if (pos == 0) return null;
    return alloc.dupe(u8, buf[0..pos]) catch null;
}

/// True when `s` is a legal pinyin syllable. Linear scan: the table is sorted
/// longest-first for the DP's greedy match, so it cannot be binary-searched,
/// and this runs at most once per syllable of one reading per keystroke.
fn isSyllable(s: []const u8) bool {
    for (syllables.all) |cand| {
        if (std.mem.eql(u8, cand, s)) return true;
    }
    return false;
}

/// True when `s` is a *proper* prefix of a legal syllable — the state of the
/// last piece while the user is still typing it (`z`, `zh`, `zho` on the way
/// to `zhong`). Used only for display: a trailing fragment like that must not
/// stop the reading from being split, otherwise `hewoz` shows as one blob and
/// the user loses the syllable boundaries mid-word (reported 2026-10-31).
fn isSyllablePrefix(s: []const u8) bool {
    if (s.len == 0) return false;
    for (syllables.all) |cand| {
        if (cand.len > s.len and std.mem.startsWith(u8, cand, s)) return true;
    }
    return false;
}

/// True when `s` splits completely into legal syllables.
///
/// A plain longest-match walk is not enough: `xian` is one syllable but
/// `xi`+`an` is also a parse, and a greedy walk that picks the wrong length
/// at one position can strand the rest. Reachability over every split point
/// answers "does *some* parse exist", which is the only question asked here.
fn syllablesOnly(s: []const u8) bool {
    if (s.len > max_reading) return false;
    var reach: [max_reading + 1]bool = undefined;
    @memset(reach[0 .. s.len + 1], false);
    reach[0] = true;
    var i: usize = 1;
    while (i <= s.len) : (i += 1) {
        var L: usize = 1;
        while (L <= max_syllable_len and L <= i) : (L += 1) {
            if (!reach[i - L]) continue;
            if (isSyllable(s[i - L .. i])) {
                reach[i] = true;
                break;
            }
        }
    }
    return reach[s.len];
}

/// Length of the longest prefix of `reading` that reads as complete syllables
/// while the remainder is a syllable the user is still typing.
///
/// Typing `hewoz` on the way to `hewozuo` used to convert as a whole: no
/// dictionary entry is spelled `hewoz`, the prefix pass looked for words
/// starting with `hewoz` and found none, so the candidate box went blank in
/// the middle of a word (reported 2026-10-31). The readable part is `hewo`,
/// and answering for it keeps the list alive; the caller reports the leftover
/// letters so a commit can put them back.
///
/// Returns null when there is nothing to trim: the reading parses as it
/// stands, or the tail is not a syllable prefix at all — `hello` and `asdf`
/// are not half-typed pinyin and must not be converted as `he` + `llo`.
pub fn partialPrefixLen(reading: []const u8) ?usize {
    const n = reading.len;
    if (n == 0) return null;
    // The reading already reads as syllables: whatever it matches, it matches
    // as a whole, and trimming would only throw away the end of a word.
    if (syllablesOnly(reading)) return null;
    var k: usize = 1;
    // A tail longer than the longest syllable cannot be a syllable prefix.
    while (k <= max_syllable_len and k < n) : (k += 1) {
        const tail = reading[n - k ..];
        // A `'` the user typed is an explicit boundary; trimming across it
        // would move a syllable the user asserted out of the reading.
        if (std.mem.indexOfScalar(u8, tail, '\'') != null) continue;
        if (!isSyllablePrefix(tail)) continue;
        const head = reading[0 .. n - k];
        if (syllablesOnly(head)) return n - k;
    }
    // Nothing parses: the whole input is the syllable being typed (`z`, `zh`,
    // `zho`). Zero means "no readable prefix" — the candidates are that
    // syllable's characters, and every one of them consumes the input, so
    // there is no leftover to put back.
    if (isSyllablePrefix(reading)) return 0;
    return null;
}

/// The reading as the composition window shows it.
///
/// A string of bare initials (`aw`, `ws`, `nh`) has no visible boundaries in
/// the raw letters — "aw" reads as one blob — so the display splits it into
/// its pieces and joins them with `'` ("a'w"), the same separator the user
/// can type by hand (`xi'an`). A reading that contains a real multi-letter
/// syllable (`nihao`, `zhongguo`, and English words like `hello`) is shown
/// exactly as typed: there the letters already spell pinyin, and apostrophes
/// would only add noise.
///
/// `buf` receives the result; the returned slice aliases it, so the caller
/// must copy it out before the next call.
pub fn displayReading(buf: []u8, reading: []const u8) []const u8 {
    if (reading.len == 0) return buf[0..0];

    var pieces: [max_reading][]const u8 = undefined;
    var count: usize = 0;
    var typed_separator = false;
    var any_multi = false;
    var pos: usize = 0;
    while (pos < reading.len and count < pieces.len) {
        if (reading[pos] == '\'') {
            // A hand-typed separator is already a boundary, so it adds no
            // piece of its own — the join below supplies the apostrophe.
            typed_separator = true;
            pos += 1;
            continue;
        }
        var take: usize = @min(max_syllable_len, reading.len - pos);
        var found: usize = 0;
        while (take > 0) : (take -= 1) {
            if (isSyllable(reading[pos .. pos + take])) {
                found = take;
                break;
            }
        }
        // A letter no syllable starts with (the `w` in `aw`) stands alone.
        if (found == 0) found = 1;
        if (found > 1) any_multi = true;
        pieces[count] = reading[pos .. pos + found];
        count += 1;
        pos += found;
    }

    // One piece: there is nothing to split.
    if (count <= 1) {
        const n = @min(reading.len, buf.len);
        @memcpy(buf[0..n], reading[0..n]);
        return buf[0..n];
    }

    // Show a split only when it means something:
    //   * the user typed a separator (`xi'''huan'''''ma` — repeats collapse);
    //   * every piece but the last is a real syllable, and the last is either
    //     a syllable or a syllable still being typed (`hewoz` → `he'wo'z`);
    //   * the reading is a run of bare initials (`aw` → `a'w`).
    // Anything else is an English word that happens to start with a syllable
    // (`hello` → `he` + junk), so it stays exactly as typed.
    var head_ok = true;
    for (pieces[0 .. count - 1]) |p| {
        if (!isSyllable(p)) {
            head_ok = false;
            break;
        }
    }
    const tail = pieces[count - 1];
    const tail_ok = isSyllable(tail) or isSyllablePrefix(tail);
    if (!typed_separator and !(head_ok and tail_ok) and any_multi) {
        const n = @min(reading.len, buf.len);
        @memcpy(buf[0..n], reading[0..n]);
        return buf[0..n];
    }

    var out: usize = 0;
    for (pieces[0..count], 0..) |p, i| {
        if (i > 0 and out < buf.len) {
            buf[out] = '\'';
            out += 1;
        }
        const k = @min(p.len, buf.len - out);
        @memcpy(buf[out .. out + k], p[0..k]);
        out += k;
    }
    return buf[0..out];
}

/// Feed every live parent slot of row `i - consumed` into row `i`.
///
/// `from` packs two things into one word: the number of compact characters this
/// step consumed (high bits) and the parent's rank (low `rank_bits` bits). An
/// abbreviation step consumes one character per syllable while an exact step
/// consumes the entry's whole compact length, so the step size cannot be
/// recovered from the segment afterwards. Packing keeps `insertSlot` unchanged
/// - it already shifts whole slots around, and a fifth parallel array would be
/// one more thing to keep in sync.
fn relax(best: [][beam]f32, back: [][beam]i32, from: [][beam]u16, i: usize, consumed: usize, add: f32, whole: bool, seg_idx: usize) void {
    const prev = i - consumed;
    // Parent rank packed into the low bits of a u16: `consumed` is at most
    // `max_seg_len` (24), so 10 bits are enough for it and 6 bits carry the
    // rank (0..63, i.e. `beam` up to 64). The old 4-bit field silently
    // truncated ranks 16..23 back to 0..7, so any path that came through a
    // lower beam slot was reconstructed from the wrong parent.
    const consumed_bits: u16 = @intCast(consumed << rank_bits);
    // The single-word bonus must live in the DP, not just at emission: the
    // k-best beam ranks by the raw DP score, so a whole-reading word (which
    // only clears it after the +10000 is added later) can be evicted by a
    // multi-segment sentence that scores higher *before* the bonus - exactly
    // what let `啊我的` bury `安慰` for `aw`. Folding it in here keeps the
    // word in the beam; emission still adds it again only for genuine
    // single-segment paths (see below), which is the same set.
    const cand0 = if (whole) add + exact_bonus else add;
    var k: usize = 0;
    while (k < beam) : (k += 1) {
        // Slots are sorted descending, so the first empty one ends it.
        if (best[prev][k] == neg_inf) break;
        insertSlot(&best[i], &back[i], &from[i], best[prev][k] + cand0, seg_idx, consumed_bits | @as(u16, @intCast(k)));
    }
}

pub fn make(allocator: Allocator) !*Converter {
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{
        .segments = &.{},
        .index = try allocator.create(Index),
        .by1 = @splat(.{}),
        .abbrev = .{},
        .syl_set = .{},
        .user = std.ArrayList(UserWord).empty,
        .user_index = std.StringHashMap(usize).init(allocator),
        .arena = std.heap.ArenaAllocator.init(allocator),
        .allocator = allocator,
    };
    errdefer state.deinit();

    // Hot-phrase priority table (see `abbrev_priority_words`). Built before the
    // dictionary is scored, because `loadDictionary` folds the bonus into each
    // segment's `abbrev_score`.
    for (abbrev_priority_words) |w| {
        state.abbrev_priority.put(allocator, w, abbrev_priority_bonus) catch {};
    }

    try loadDictionary(state);
    try loadSyllables(state);
    buildIndex(state.index, state.segments);
    state.by1 = buildBy1(state.segments);
    try buildAbbrev(state);

    const self = try allocator.create(Converter);
    errdefer allocator.destroy(self);
    self.* = .{ .name = "Chinese", .vtable = vtable, .data = state, .allocator = allocator };
    return self;
}

const std_tests = std.testing;

test "nihao -> 你好" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(),"nihao");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len >= 1);
    try std_tests.expectEqualStrings("你好", out.items[0].text);
    try std_tests.expectEqualStrings("nihao", out.items[0].reading);
}

test "未拼完的前缀也有候选 (n / nih)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    // "nih" 拼不出完整音节，但它是 nihao 的前缀 —— 候选窗必须已经有东西可显示。
    var out = try c.convert(gpa.allocator(), "nih");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 0);
    try std_tests.expectEqualStrings("你好", out.items[0].text);

    // 单个字母同样要给候选，否则用户敲下第一个键时窗口是空的。
    var one = try c.convert(gpa.allocator(), "n");
    defer one.deinit(gpa.allocator());
    try std_tests.expect(one.items.len > 0);
}

test "整串精确匹配排在前缀候选之前 (ni -> 你)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "ni");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("你", out.items[0].text);
    // 你好 也以 ni 开头，应当作为后续候选出现。
    var found = false;
    for (out.items) |item| {
        if (std.mem.eql(u8, item.text, "你好")) found = true;
    }
    try std_tests.expect(found);
}

test "zhongguo -> 中国" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(),"zhongguo");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("中国", out.items[0].text);
}

test "shanghai -> 上海" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(),"shanghai");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("上海", out.items[0].text);
}

test "guojia -> 国家 (整词优先于逐字)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(),"guojia");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("国家", out.items[0].text);
}

test "unknown syllable -> no candidates" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    // Non-letters cannot be a syllable or an abbreviation initial, so there is
    // nothing to offer. (A string of valid initials like "qqq" now yields
    // abbreviation candidates - that is the 简拼 feature working, not a bug.)
    var out = try c.convert(gpa.allocator(), "123");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqual(@as(usize, 0), out.items.len);
}

test "single syllable -> 字 (direct)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(),"ni");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("你", out.items[0].text);
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "xianzai -> 现在 (新增词)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "xianzai");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("现在", out.items[0].text);
}

test "shijian -> 时间 (新增词)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "shijian");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("时间", out.items[0].text);
}

test "meiyou -> 没有 (整词优先于 没+有)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "meiyou");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("没有", out.items[0].text);
}

test "yisheng -> 医生 (新增词)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "yisheng");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("医生", out.items[0].text);
}

test "huoche -> 火车 (新增词)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "huoche");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("火车", out.items[0].text);
}

test "xinxi -> 信息 (新增词)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "xinxi");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("信息", out.items[0].text);
}

test "wohenxihuan -> 我很喜欢 (整词优先组合句)" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "wohenxihuan");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("我很喜欢", out.items[0].text);
    // 我很喜欢 is a real dictionary entry (rime-ice), so the whole word wins as
    // a single segment rather than being assembled from 我+很+喜+欢.
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "homophones: one syllable yields several distinct characters" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "shi");
    defer out.deinit(gpa.allocator());
    // The best-scoring homophone first, and enough alternatives that the
    // candidate window has something to page through.
    try std_tests.expectEqualStrings("是", out.items[0].text);
    try std_tests.expect(out.items.len >= 5);
    var found_shi = false;
    var found_shigan = false;
    for (out.items) |item| {
        if (std.mem.eql(u8, item.text, "十")) found_shi = true;
        if (std.mem.eql(u8, item.text, "事")) found_shigan = true;
    }
    try std_tests.expect(found_shi);
    try std_tests.expect(found_shigan);
    // All single-syllable paths are words, not sentences.
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "apostrophe: xi'an segments as xi+an, xian does not" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    // With the separator the dictionary word matches exactly.
    var out = try c.convert(gpa.allocator(), "xi'an");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 0);
    try std_tests.expectEqualStrings("西安", out.items[0].text);

    // Without it, "xian" is the single syllable 先 and must never reach 西安.
    var plain = try c.convert(gpa.allocator(), "xian");
    defer plain.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("先", plain.items[0].text);
    for (plain.items) |item| {
        try std_tests.expect(!std.mem.eql(u8, item.text, "西安"));
    }
}

// A typed `'` asserts a syllable boundary, so the chunk count decides how the
// reading is read: `w'a'n'` is three syllables and can only be 我爱你
// (wo-ai-ni), never the one-syllable 万 that `wan` would give.
test "apostrophe: chunk count picks the syllable split" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var out = try c.convert(gpa.allocator(), "w'a'n'");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 0);
    try std_tests.expectEqualStrings("我爱你", out.items[0].text);

    // The trailing separator changes nothing about the split.
    var no_tail = try c.convert(gpa.allocator(), "w'a'n");
    defer no_tail.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("我爱你", no_tail.items[0].text);

    // One separator is two syllables: xi|an, so 先 must not appear.
    var xi_an = try c.convert(gpa.allocator(), "xi'an");
    defer xi_an.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("西安", xi_an.items[0].text);
    for (xi_an.items) |item| {
        try std_tests.expect(!std.mem.eql(u8, item.text, "先"));
    }
}

test "apostrophe: a lone separator is not a reading" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "'");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqual(@as(usize, 0), out.items.len);
}

test "displayReading separates a string of bare initials" {
    var buf: [max_reading]u8 = undefined;
    // `aw` is the abbreviation a(啊) + w(我的): the raw letters give no hint
    // of the split, so the composition shows it.
    try std_tests.expectEqualStrings("a'w", displayReading(&buf, "aw"));
    try std_tests.expectEqualStrings("w's", displayReading(&buf, "ws"));
    try std_tests.expectEqualStrings("a's", displayReading(&buf, "as"));
    try std_tests.expectEqualStrings("n'h", displayReading(&buf, "nh"));
    try std_tests.expectEqualStrings("w'd'c", displayReading(&buf, "wdc"));
    // A single letter is its own reading, not something to split.
    try std_tests.expectEqualStrings("w", displayReading(&buf, "w"));
    try std_tests.expectEqualStrings("", displayReading(&buf, ""));
}

test "displayReading splits pinyin into syllables" {
    var buf: [max_reading]u8 = undefined;
    try std_tests.expectEqualStrings("ni'hao", displayReading(&buf, "nihao"));
    try std_tests.expectEqualStrings("xian", displayReading(&buf, "xian"));
    try std_tests.expectEqualStrings("zhong'guo", displayReading(&buf, "zhongguo"));
    try std_tests.expectEqualStrings("wo'shi'ni'die", displayReading(&buf, "woshinidie"));
    try std_tests.expectEqualStrings("xi'huan'ma", displayReading(&buf, "xihuanma"));
    // A syllable still being typed keeps the split alive: `hewoz` is he+wo+z
    // with `z` on its way to a syllable, and losing the boundaries mid-word
    // was reported 2026-10-31 ("打 hewoz 的时候没分字了").
    try std_tests.expectEqualStrings("he'wo'z", displayReading(&buf, "hewoz"));
    try std_tests.expectEqualStrings("ni'h", displayReading(&buf, "nih"));
    try std_tests.expectEqualStrings("zhong'g", displayReading(&buf, "zhongg"));
    // English letters that happen to contain a syllable stay untouched.
    try std_tests.expectEqualStrings("hello", displayReading(&buf, "hello"));
    // A hand-typed separator survives, and repeats collapse to one.
    try std_tests.expectEqualStrings("xi'an", displayReading(&buf, "xi'an"));
    try std_tests.expectEqualStrings("xi'huan'ma", displayReading(&buf, "xi'''huan'''''ma"));
    try std_tests.expectEqualStrings("a'", displayReading(&buf, "a'"));
}

test "a half-typed last syllable leaves a readable prefix" {
    // The user is still spelling the last syllable: the readable part is the
    // prefix, and the leftover letters are what is being typed.
    try std_tests.expectEqual(@as(?usize, 4), partialPrefixLen("hewoz"));
    try std_tests.expectEqual(@as(?usize, 4), partialPrefixLen("hewozh"));
    // `nihaoa` needs no trim: it parses as ni|ha|o|a, so it is matched whole
    // (however badly) rather than cut down to `nihao`.
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("nihaoa"));
    // Nothing to trim: the reading already reads as syllables, so it is
    // matched whole even when the dictionary has nothing for it.
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("hewozuo"));
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("ke"));
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("xian"));
    // Not pinyin: an English word or a random run must not be converted as
    // whatever syllable it happens to start with (`hello` → 和 + `llo`).
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("hello"));
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("asdf"));
    // A `'` the user typed is a boundary they asserted; never trim across it.
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("he'woz"));
    // A lone initial parses to nothing at all: zero means "the whole input is
    // the syllable being typed", not "no half-typed syllable here".
    try std_tests.expectEqual(@as(?usize, 0), partialPrefixLen("z"));
    try std_tests.expectEqual(@as(?usize, 0), partialPrefixLen("zh"));
    try std_tests.expectEqual(@as(?usize, 0), partialPrefixLen("zho"));
    // A letter that is itself a syllable is not a half-typed one.
    try std_tests.expectEqual(@as(?usize, null), partialPrefixLen("a"));
}

test "firstSyllableLen finds the split for 逐音节选字" {
    try std_tests.expectEqual(@as(usize, 2), firstSyllableLen("hebi"));
    try std_tests.expectEqual(@as(usize, 2), firstSyllableLen("nihao"));
    try std_tests.expectEqual(@as(usize, 5), firstSyllableLen("zhongguo"));
    try std_tests.expectEqual(@as(usize, 2), firstSyllableLen("hewoz"));
    // A hand-typed separator is the boundary the user asserted, even when the
    // leading chunk is a bare initial (`w` in `w'a'ni` = wo-ai-ni), so 逐音节
    // 选字 can start from the front instead of being disabled.
    try std_tests.expectEqual(@as(usize, 2), firstSyllableLen("xi'an"));
    try std_tests.expectEqual(@as(usize, 1), firstSyllableLen("w'a'ni"));
    try std_tests.expectEqual(@as(usize, 1), firstSyllableLen("a'w"));
    // Nothing to split: the reading is one syllable already.
    try std_tests.expectEqual(@as(usize, 0), firstSyllableLen("he"));
    try std_tests.expectEqual(@as(usize, 0), firstSyllableLen("xian"));
    try std_tests.expectEqual(@as(usize, 0), firstSyllableLen("wo"));
    try std_tests.expectEqual(@as(usize, 0), firstSyllableLen(""));
}

test "an abbreviation is not split into a syllable plus a tail" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    // `nh` also looks like `n` (嗯) plus a half-typed `h`, but it is the
    // whole-word abbreviation of 你好 and that is what must come back.
    var nh = try c.convert(gpa.allocator(), "nh");
    defer nh.deinit(gpa.allocator());
    try std_tests.expect(nh.items.len > 0);
    try std_tests.expectEqualStrings("你好", nh.items[0].text);
    try std_tests.expectEqual(@as(?[]const u8, null), tailFor(c, "nh"));

    // A reading that is not an abbreviation still reports its leftover, and a
    // lone initial reports nothing (every candidate consumes it).
    try std_tests.expectEqualStrings("z", tailFor(c, "hewoz").?);
    try std_tests.expectEqual(@as(?[]const u8, null), tailFor(c, "z"));
    try std_tests.expectEqual(@as(?[]const u8, null), tailFor(c, "nihao"));
}

test "a lone initial offers its characters first" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var list = try c.convert(gpa.allocator(), "z");
    defer list.deinit(gpa.allocator());
    try std_tests.expect(list.items.len > 0);

    // Typing `z` is "I am starting a z-syllable", so the single characters
    // lead — 在, 做, 最 … — not the two-character words the prefix pass
    // happens to rank first (自己, 这个). Reported 2026-11-01.
    try std_tests.expectEqualStrings("在", list.items[0].text);
    for (list.items[0..8]) |it| {
        try std_tests.expectEqual(@as(usize, 3), it.text.len); // one CJK char
    }
    // They all consume the input, so nothing is appended on commit.
    try std_tests.expect(list.items[0].tail_done);

    // A longer half-typed syllable narrows the characters to its syllables.
    var zh = try c.convert(gpa.allocator(), "zho");
    defer zh.deinit(gpa.allocator());
    try std_tests.expect(zh.items.len > 0);
    try std_tests.expectEqualStrings("中", zh.items[0].text);
}

test "hewoz completes the syllable still being typed" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var list = try c.convert(gpa.allocator(), "hewoz");
    defer list.deinit(gpa.allocator());
    try std_tests.expect(list.items.len > 0);

    // `z` is a syllable the user is still spelling, so the list must show
    // where the word can go — 和我走 / 和我在 / 和我做 are 和我 plus the
    // missing syllable, which no dictionary entry contains.
    const want = [_][]const u8{ "和我在", "和我走", "和我做" };
    for (want) |w| {
        var found = false;
        for (list.items) |it| {
            if (std.mem.eql(u8, it.text, w)) {
                found = true;
                break;
            }
        }
        try std_tests.expect(found);
    }

    // They lead, and they own the tail: their text already contains the
    // syllable, so the adapter must not append `z` on commit.
    try std_tests.expect(list.items[0].tail_done);
    // The plain prefix is still offered for the case where the user really
    // means 和我 and the `z` starts the next word.
    var plain_found = false;
    for (list.items) |it| {
        if (std.mem.eql(u8, it.text, "和我")) {
            plain_found = true;
            try std_tests.expect(!it.tail_done);
        }
    }
    try std_tests.expect(plain_found);
}

test "user words outrank built-ins and count commits" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    // The user prefers 你好啊 for nihao: it must beat the built-in 你好.
    c.vtable.learn_choice.?(c, "nihao", "你好啊");
    var out = try c.convert(gpa.allocator(), "nihao");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("你好啊", out.items[0].text);
    try std_tests.expectEqual(@as(usize, 1), userWordCount(c));

    // A second commit bumps the count rather than adding a twin entry.
    c.vtable.learn_choice.?(c, "nihao", "你好啊");
    try std_tests.expectEqual(@as(usize, 1), userWordCount(c));
    const words = userWords(c);
    try std_tests.expectEqualStrings("nihao", words[0].pinyin);
    try std_tests.expectEqualStrings("你好啊", words[0].text);
    try std_tests.expectEqual(@as(u32, 2), words[0].count);

    // A fresh converter can be primed from disk with the same shape.
    const c2 = try make(gpa.allocator());
    defer c2.vtable.destroy(c2);
    for (userWords(c)) |w| setUserWord(c2, w.pinyin, w.text, w.count);
    var out2 = try c2.convert(gpa.allocator(), "nihao");
    defer out2.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("你好啊", out2.items[0].text);
}

test "a learned fragment must not outscore the syllable it sits inside" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    // The regression this guards: committing 啊 for the reading `a` taught the
    // engine a word worth ~325 points, far above any built-in segment. The DP
    // then found `xian` = 西 + 啊 + 嗯, glued the learned 啊 onto the `a`
    // inside the syllable `xian`, and outscored 先. `shijian` -> 实际啊嗯 the
    // same way (shi + ji + 啊 + n). A learned word must win the reading it was
    // committed for, never rearrange someone else's syllable.
    c.vtable.learn_choice.?(c, "a", "啊");
    var out = try c.convert(gpa.allocator(), "xian");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("先", out.items[0].text);
    var out2 = try c.convert(gpa.allocator(), "shijian");
    defer out2.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("时间", out2.items[0].text);

    // The learning itself is untouched: the reading it was committed for.
    var out3 = try c.convert(gpa.allocator(), "a");
    defer out3.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("啊", out3.items[0].text);

    // A word committed for a single-syllable reading still beats the
    // single-character bonus that favours 先, which is the whole point of
    // scoring a whole-reading word above the dictionary.
    c.vtable.learn_choice.?(c, "xian", "西安");
    var out4 = try c.convert(gpa.allocator(), "xian");
    defer out4.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("西安", out4.items[0].text);

    // The same word as a *fragment* of a longer reading keeps its usefulness:
    // a learned 你好啊 still takes part in `nihaoma` (the built-in 你好吗 wins
    // that reading outright, being a dictionary word of its own).
    c.vtable.learn_choice.?(c, "nihao", "你好啊");
    var out5 = try c.convert(gpa.allocator(), "nihaoma");
    defer out5.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("你好吗", out5.items[0].text);
    var found = false;
    for (out5.items) |cand| {
        if (std.mem.eql(u8, cand.text, "你好啊吗")) found = true;
    }
    try std_tests.expect(found);
}

test "a raw commit teaches the dictionary nothing" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    // "asdf" committed verbatim is a typo, not a word.
    c.vtable.learn_choice.?(c, "asdf", "asdf");
    try std_tests.expectEqual(@as(usize, 0), userWordCount(c));
    // An empty pair is ignored too.
    c.vtable.learn_choice.?(c, "", "x");
    c.vtable.learn_choice.?(c, "ni", "");
    try std_tests.expectEqual(@as(usize, 0), userWordCount(c));
}

test "committed sentences come back as the top candidate" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    // A phrase assembled from several words, committed once, is remembered
    // as one user entry. It is a single dictionary segment, so it comes back
    // as a word (the user dictionary stores whole phrases, not paths).
    c.vtable.learn_choice.?(c, "wohenxihuan", "我很喜爱");
    var out = try c.convert(gpa.allocator(), "wohenxihuan");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("我很喜爱", out.items[0].text);
    try std_tests.expectEqual(CandidateKind.word, out.items[0].kind);
}

test "enough candidates to page: a long reading fills the window" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    // "shi" alone gives every homophone; with the window paging ten rows at
    // a time there must be more than one page available for paging to mean
    // anything.
    var out = try c.convert(gpa.allocator(), "shi");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 5);
    // Scores are non-increasing: the list is ranked best-first.
    for (out.items[1..], 0..) |item, idx| {
        try std_tests.expect(out.items[idx].score >= item.score);
    }
}

test "a phrase learned under a wrong spelling still leads under the right one" {
    // 好吃吗 is three syllables (hǎo-chī-ma); a careless user may store it as
    // the four-letter string `hcma` (treating the `a` of `ma` as a separate
    // initial). The matcher must derive the canonical pinyin from the Chinese
    // text, so the phrase leads however the reading is typed afterwards.
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    setUserWord(c, "hcma", "好吃吗", 3);
    for ([_][]const u8{ "hcma", "hcm", "haochima" }) |r| {
        var out = try c.convert(gpa.allocator(), r);
        defer out.deinit(gpa.allocator());
        try std_tests.expectEqualStrings("好吃吗", out.items[0].text);
    }
    // The canonical reading also survives a direct commit of the right spelling.
    c.learnChoice("haochima", "好吃吗");
    var out = try c.convert(gpa.allocator(), "haochima");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("好吃吗", out.items[0].text);
}

test "a word committed by 逐音节选字 leads under its initials too" {
    // `jiahao` picked one character at a time is 嘉豪, and the pair the adapter
    // learns is (jiahao, 嘉豪) — the whole spelling, not the last syllable.
    // That is what makes `jh` find it next time (reported 2026-11-01: "选了
    // 嘉豪后要有记忆，下次我打 jh 那能快速记忆到嘉豪").
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    c.learnChoice("jiahao", "嘉豪");
    var by_initials = try c.convert(gpa.allocator(), "jh");
    defer by_initials.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("嘉豪", by_initials.items[0].text);

    var by_spelling = try c.convert(gpa.allocator(), "jiahao");
    defer by_spelling.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("嘉豪", by_spelling.items[0].text);
}

test "a user word sharing only initials must not hijack a full spelling" {
    // 设置 learned under the abbreviation `sz` shares its initials `sz` with the
    // full spelling `shuangzi` (双子). A complete spelling must never be captured
    // by an initials-only match: typing `shuangzi` leads 双子, and 设置 (whose
    // canonical pinyin is shezhi, not shuangzi) must not appear. Typing the bare
    // abbreviation `sz` still leads 设置, so the learned word is not lost.
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    setUserWord(c, "sz", "设置", 1);

    var out = try c.convert(gpa.allocator(), "shuangzi");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("双子", out.items[0].text);
    for (out.items) |it| {
        try std_tests.expect(!std.mem.eql(u8, it.text, "设置"));
    }

    var out2 = try c.convert(gpa.allocator(), "sz");
    defer out2.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("设置", out2.items[0].text);
}

test "zybhb abbreviation leads the whole-phrase 这样不好吧" {
    // A pure-initials reading should surface the complete phrase whose initials
    // it spells (Microsoft-Pinyin style), not a concatenation of random words.
    // 这样不好吧 has initials zybhb and is in the dictionary for exactly this.
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "zybhb");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("这样不好吧", out.items[0].text);
    // The whole-phrase match must outrank the two-word abbreviation assemblies.
    var found_whole = false;
    for (out.items) |it| {
        if (std.mem.eql(u8, it.text, "这样不好吧")) found_whole = true;
    }
    try std_tests.expect(found_whole);
}

test "shuangzi spelled reading leads the exact word 双子, not the sz abbreviation 设置" {
    // shuangzi fully spells shuang+zi. The spelled word 双子 must outrank the
    // sz abbreviation 设置 (she zhi): a complete spelling is never an abbreviation.
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "shuangzi");
    defer out.deinit(gpa.allocator());
    try std_tests.expectEqualStrings("双子", out.items[0].text);
}

// `xihuanma` is 喜欢吗 (xi-huan-ma), the everyday reading. Reported 2026-10-31
// as "现在是西湖啊嗯唔啊": the beam preferred four one-character words over the
// two dictionary words plus a particle.
test "xihuanma prefers 喜欢吗 over single characters" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);
    var out = try c.convert(gpa.allocator(), "xihuanma");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 0);
    try std_tests.expectEqualStrings("喜欢吗", out.items[0].text);
}

// Reported 2026-10-31: "拼音打 xi'''huan'''''ma，多个 ' 就不要显示了，只要一个
// ' 就够了". The display already collapsed them, but the matcher recorded one
// syllable boundary per `'` character, so the reading claimed five boundaries
// where the user asserted two — no entry has seven syllables, `segMatch`
// rejected all of them, and the list degenerated to `ma*` prefix completions.
test "a run of separators is one syllable boundary" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    for ([_][]const u8{ "xi'huan'ma", "xi''huan''ma", "xi'''huan'''''ma" }) |reading| {
        var out = try c.convert(gpa.allocator(), reading);
        defer out.deinit(gpa.allocator());
        try std_tests.expect(out.items.len > 0);
        try std_tests.expectEqualStrings("喜欢吗", out.items[0].text);
    }
}

// The user's own dictionary can contain short entries learned from earlier
// commits (`a` -> 啊, `nm` -> 嗯唔). A path that splits `xihuanma` into those
// fragments used to collect enough user bonus to pay for its extra split
// penalties and beat 喜欢吗 — the split penalty has to stay above what one
// fragment can earn.
test "learned fragments cannot outvote a real word" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var i: usize = 0;
    while (i < 13) : (i += 1) c.vtable.learn_choice.?(c, "a", "啊");
    c.vtable.learn_choice.?(c, "nm", "嗯唔");
    c.vtable.learn_choice.?(c, "mn", "唔嗯");

    var out = try c.convert(gpa.allocator(), "xihuanma");
    defer out.deinit(gpa.allocator());
    try std_tests.expect(out.items.len > 0);
    try std_tests.expectEqualStrings("喜欢吗", out.items[0].text);
}

// Reported 2026-10-31: "沃土 打不出来，是不是词库不全啊？打 wo 只有 10 个候选".
// Both symptoms had one cause: the generator filtered the upstream data at
// weight >= 10000, which discarded every entry between 1000 and 10000 — 沃土
// (2089) among them, and most of the tail of every single-syllable list. The
// floor is now 1000, so the list a user pages through is the one the upstream
// data actually ranks, not a truncated one.
test "the dictionary is broad: wo fills a list and wotu offers 沃土" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var wo = try c.convert(gpa.allocator(), "wo");
    defer wo.deinit(gpa.allocator());
    // The old dictionary produced 10 here, which is what made the user suspect
    // truncation. 我 leads (it is the most typed word in the language).
    try std_tests.expect(wo.items.len >= 20);
    try std_tests.expectEqualStrings("我", wo.items[0].text);

    // 沃土 must be reachable. It does not lead `wotu`: 我吐 (20895) outranks it
    // on frequency, which is the correct behaviour for an IME — the word has to
    // be in the list, not necessarily first.
    var wotu = try c.convert(gpa.allocator(), "wotu");
    defer wotu.deinit(gpa.allocator());
    var found = false;
    for (wotu.items) |it| {
        if (std.mem.eql(u8, it.text, "沃土")) found = true;
    }
    try std_tests.expect(found);
}

// Reported 2026-10-31 (twice): first "wo 单个字怎么才 10 个候选，很多字和词
// 都不全" — the k-best beam (then 12) had already dropped everything past the
// twelfth before emission. Then, after the beam grew to 24: "wo 不止 22 个
// 单字啊？你看 ke 有多少个字，连单个字词库都不完整". The dictionary had the
// characters all along (`wo` 64, `ke` 93); the beam was still the hard cap,
// because a single-syllable reading is pure beam competition. The shortcut
// now emits the whole set from the bucket index, so the test pins the full
// count, not a floor the beam happens to survive.
test "one syllable lists its whole homophone set" {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const c = try make(gpa.allocator());
    defer c.vtable.destroy(c);

    var out = try c.convert(gpa.allocator(), "wo");
    defer out.deinit(gpa.allocator());
    var singles: usize = 0;
    var has_wo: bool = false;
    var has_e: bool = false;
    for (out.items) |it| {
        if (it.kind != .word) continue;
        singles += 1;
        if (std.mem.eql(u8, it.text, "沃")) has_wo = true;
        if (std.mem.eql(u8, it.text, "硪")) has_e = true;
    }
    // The dictionary holds 64 `wo` characters; the whole set must surface,
    // not just the ones a beam width happens to let through.
    try std_tests.expect(singles >= 60);
    try std_tests.expect(has_wo);
    try std_tests.expect(has_e);
    // The reading is still led by the character people actually type.
    try std_tests.expectEqualStrings("我", out.items[0].text);

    // `ke` is the user's own example: 93 characters in the dictionary.
    var ke = try c.convert(gpa.allocator(), "ke");
    defer ke.deinit(gpa.allocator());
    var ke_singles: usize = 0;
    for (ke.items) |it| {
        if (it.kind == .word) ke_singles += 1;
    }
    try std_tests.expect(ke_singles >= 90);
    try std_tests.expectEqualStrings("可", ke.items[0].text);

    // The largest set in the dictionary: 461 characters for `yi`. It has to
    // come back whole — the reply is sized for exactly this (`proto
    // .max_candidates` = 512), because a cap here is a cap on the dictionary
    // the user can see.
    var yi = try c.convert(gpa.allocator(), "yi");
    defer yi.deinit(gpa.allocator());
    var yi_singles: usize = 0;
    for (yi.items) |it| {
        if (it.kind == .word) yi_singles += 1;
    }
    try std_tests.expect(yi_singles >= 450);
    try std_tests.expectEqualStrings("一", yi.items[0].text);
}
