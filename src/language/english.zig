const std = @import("std");
const converter = @import("../converter.zig");
const Converter = converter.Converter;
const Candidate = converter.Candidate;

/// Full English dictionary, embedded at compile time so `zig build test` is
/// self-contained (no network or runtime file dependency). The source file
/// `src/dict/english.txt` is 9,894 ordinal-sorted, duplicate-free lowercase words.
const dict_bytes = @embedFile("../dict/english.txt");

/// Cap on candidates returned per convert. All matches are scored and sorted,
/// then truncated to this many so the TUI stays responsive.
const MAX_CANDIDATES = 64;

/// Score given to apostrophe candidates (`w's`, `don't`, ...). Plain prefix
/// completions top out at `100 - 0.5 * len` (<= 100), so anything above 100
/// always sorts first — unless the user has learned the plain form enough to
/// push it past this, which is exactly the desired override.
const apostrophe_score: f32 = 150.0;

/// Contractions typed without the apostrophe. A pinyin layout has no `'` key
/// reachable in English mode, so `dont` must still yield `don't`. Keys are the
/// literal input; values keep their conventional capitalization (`I'm`).
/// Deliberately excludes entries whose plain form dominates the meaning
/// (`ill`, `id`, `well`, `were`, `lets`): those stay plain words. A learned
/// selection can still promote a contraction (see `learnedBoost`).
const abbreviations = std.StaticStringMap([]const u8).initComptime(.{
    .{ "aint", "ain't" },
    .{ "arent", "aren't" },
    .{ "cant", "can't" },
    .{ "couldnt", "couldn't" },
    .{ "couldve", "could've" },
    .{ "didnt", "didn't" },
    .{ "doesnt", "doesn't" },
    .{ "dont", "don't" },
    .{ "hadnt", "hadn't" },
    .{ "hasnt", "hasn't" },
    .{ "havent", "haven't" },
    .{ "hed", "he'd" },
    .{ "hes", "he's" },
    .{ "howre", "how're" },
    .{ "hows", "how's" },
    .{ "im", "I'm" },
    .{ "isnt", "isn't" },
    .{ "itll", "it'll" },
    .{ "ive", "I've" },
    .{ "mightve", "might've" },
    .{ "mustve", "must've" },
    .{ "oclock", "o'clock" },
    .{ "shed", "she'd" },
    .{ "shes", "she's" },
    .{ "shouldnt", "shouldn't" },
    .{ "shouldve", "should've" },
    .{ "thatll", "that'll" },
    .{ "thats", "that's" },
    .{ "theres", "there's" },
    .{ "theyd", "they'd" },
    .{ "theyll", "they'll" },
    .{ "theyre", "they're" },
    .{ "theyve", "they've" },
    .{ "tis", "'tis" },
    .{ "twas", "'twas" },
    .{ "wasnt", "wasn't" },
    .{ "werent", "weren't" },
    .{ "weve", "we've" },
    .{ "whatll", "what'll" },
    .{ "whatre", "what're" },
    .{ "whats", "what's" },
    .{ "whatve", "what've" },
    .{ "whens", "when's" },
    .{ "wheres", "where's" },
    .{ "wholl", "who'll" },
    .{ "whos", "who's" },
    .{ "whove", "who've" },
    .{ "wont", "won't" },
    .{ "wouldnt", "wouldn't" },
    .{ "wouldve", "would've" },
    .{ "yall", "y'all" },
    .{ "youd", "you'd" },
    .{ "youll", "you'll" },
    .{ "youre", "you're" },
    .{ "youve", "you've" },
});

pub const State = struct {
    /// Parsed dictionary words, sorted lexicographically.
    words: []const []const u8,
    /// User learning: word -> selection count. Higher count boosts rank.
    learned: std.StringHashMap(u32),
    /// Generated `X's` forms, keyed by the input that produced them. Candidate
    /// text must outlive the returned list (callers only free the backing
    /// array), so generated strings are owned here and freed in `deinit`.
    possessives: std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,

    fn deinit(self: *State) void {
        var it = self.possessives.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.possessives.deinit();
        for (self.words) |w| self.allocator.free(w);
        self.allocator.free(self.words);
        self.learned.deinit();
    }
};

fn lowerBound(words: []const []const u8, key: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = words.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, words[mid], key)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Score: shorter words are more likely intended completions; each recorded
/// user selection adds a boost so frequently-used words climb the ranking.
fn scoreWord(word: []const u8, learned: *const std.StringHashMap(u32)) f32 {
    const base = 100.0 - @as(f32, @floatFromInt(word.len)) * 0.5;
    const boost = if (learned.get(word)) |n| @as(f32, @floatFromInt(n)) * 5.0 else 0.0;
    return base + boost;
}

fn scoreLessThan(_: void, lhs: Candidate, rhs: Candidate) bool {
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    if (lhs.text.len != rhs.text.len) return lhs.text.len < rhs.text.len;
    return std.mem.lessThan(u8, lhs.text, rhs.text);
}

fn convert(self: *Converter, allocator: std.mem.Allocator, input: []const u8, out: *std.ArrayList(Candidate)) error{OutOfMemory}!void {
    const state = self.cast(State);
    const lo = lowerBound(state.words, input);
    var i = lo;
    while (i < state.words.len and std.mem.startsWith(u8, state.words[i], input)) : (i += 1) {
        const word = state.words[i];
        try out.append(allocator, .{
            .text = word,
            .reading = word,
            .score = scoreWord(word, &state.learned),
            .kind = .completion,
        });
    }
    try appendApostrophes(state, allocator, input, out);
    std.mem.sort(Candidate, out.items, {}, scoreLessThan);
    if (out.items.len > MAX_CANDIDATES) out.items = out.items[0..MAX_CANDIDATES];
}

/// Exact dictionary lookup, exploiting the sorted order.
fn isDictionaryWord(state: *const State, word: []const u8) bool {
    const lo = lowerBound(state.words, word);
    return lo < state.words.len and std.mem.eql(u8, state.words[lo], word);
}

/// Score penalty applied when the typed input is itself a dictionary word
/// whose plain meaning clearly dominates (`its`, `cats`, `his`, ...): the
/// apostrophe reading is still offered, just below the plain word. Two-letter
/// dictionary words are exempt — nobody types `ws` meaning the plural of "w" —
/// and a word that *is* an abbreviation key (`dont`, `cant`) is exempt too,
/// because that is the overwhelmingly likely intent in an IME.
fn demoteApostrophe(state: *const State, input: []const u8) bool {
    if (input.len < 3) return false;
    if (abbreviations.get(input) != null) return false;
    return isDictionaryWord(state, input);
}

/// Append `w's` / `don't` style candidates. English input on a pinyin layout
/// cannot type `'`, so these are recovered from the bare spelling instead.
fn appendApostrophes(state: *State, allocator: std.mem.Allocator, input: []const u8, out: *std.ArrayList(Candidate)) !void {
    if (input.len == 0) return;
    const score = if (demoteApostrophe(state, input)) apostrophe_score - 60.0 else apostrophe_score;

    // 1. Explicit contraction table (handles irregular spellings: `im`, `wont`).
    if (abbreviations.get(input)) |full| {
        try appendUnique(allocator, state, out, full, score);
    }
    // 2. Generic possessive: `<word>s` -> `<word>'s` when the stem is a word.
    if (input[input.len - 1] == 's') {
        const stem = input[0 .. input.len - 1];
        if (stem.len > 0 and isDictionaryWord(state, stem)) {
            const text = try possessiveText(state, stem);
            try appendUnique(allocator, state, out, text, score);
        }
    }
}

/// Upper bound on cached possessive forms. The map is keyed by user input, so
/// without a cap a long-lived process could grow it without limit; hitting the
/// cap drops the whole cache (the forms are trivially regenerated).
const max_possessives = 4096;

/// `w` -> `w's`, cached so the returned candidate text stays owned by `State`
/// (callers free only the list's backing array, never the strings).
fn possessiveText(state: *State, stem: []const u8) ![]const u8 {
    if (state.possessives.get(stem)) |text| return text;
    if (state.possessives.count() >= max_possessives) {
        var it = state.possessives.iterator();
        while (it.next()) |kv| {
            state.allocator.free(kv.key_ptr.*);
            state.allocator.free(kv.value_ptr.*);
        }
        state.possessives.clearRetainingCapacity();
    }
    const built = try std.fmt.allocPrint(state.allocator, "{s}'s", .{stem});
    errdefer state.allocator.free(built);
    const key = try state.allocator.dupe(u8, stem);
    try state.possessives.put(key, built);
    return built;
}

/// Append an apostrophe candidate unless the same text is already present
/// (`thats` yields `that's` from both the table and the possessive rule).
fn appendUnique(allocator: std.mem.Allocator, state: *State, out: *std.ArrayList(Candidate), text: []const u8, score: f32) !void {
    for (out.items) |c| {
        if (std.mem.eql(u8, c.text, text)) return;
    }
    try out.append(allocator, .{
        .text = text,
        .reading = text,
        .score = score + learnedBoost(&state.learned, text),
        .kind = .completion,
    });
}

/// Learned-count boost, shared with `scoreWord`.
fn learnedBoost(learned: *const std.StringHashMap(u32), word: []const u8) f32 {
    if (learned.get(word)) |n| return @as(f32, @floatFromInt(n)) * 5.0;
    return 0.0;
}

/// Record a user selection, boosting the word's future ranking.
fn learn(self: *Converter, word: []const u8) void {
    const state = self.cast(State);
    const gop = state.learned.getOrPut(word) catch return;
    if (gop.found_existing) {
        gop.value_ptr.* += 1;
    } else {
        // 0.17's getOrPut leaves fresh value slots `undefined`; the caller
        // must write the initial value before any other use.
        gop.value_ptr.* = 1;
    }
}

/// The adapter reports both halves of a commit; for English the reading *is*
/// the word, so whichever is non-empty is the one that was chosen.
fn learnChoice(self: *Converter, reading: []const u8, text: []const u8) void {
    const word = if (text.len > 0) text else reading;
    if (word.len == 0) return;
    learn(self, word);
}

/// Serialize learned frequencies to a JSON object, e.g. `{"hello":3,"zebra":1}`.
/// All dictionary words are `[a-z]+`, so no escaping is required.
pub fn serializeLearned(self: *Converter, allocator: std.mem.Allocator) ![]u8 {
    const state = self.cast(State);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.append(allocator, '{');
    var it = state.learned.iterator();
    var first = true;
    while (it.next()) |kv| {
        if (!first) try buf.append(allocator, ',');
        first = false;
        try buf.print(allocator, "\"{s}\":{d}", .{ kv.key_ptr.*, kv.value_ptr.* });
    }
    try buf.append(allocator, '}');
    return buf.toOwnedSlice(allocator);
}

/// Parse a JSON object of `{"word":count,...}` into the learned map.
/// Tolerates whitespace; replaces any existing counts.
pub fn deserializeLearned(self: *Converter, json: []const u8) !void {
    const state = self.cast(State);
    state.learned.clearRetainingCapacity();
    var i: usize = skipWs_(json, 0);
    if (i >= json.len or json[i] != '{') return;
    i += 1;
    i = skipWs_(json, i);
    if (i < json.len and json[i] == '}') return; // empty object
    while (true) {
        i = skipWs_(json, i);
        if (i >= json.len or json[i] != '"') return; // malformed; stop
        i += 1;
        const key_start = i;
        while (i < json.len and json[i] != '"') i += 1;
        if (i >= json.len) return;
        const key = json[key_start..i];
        i += 1; // closing quote
        i = skipWs_(json, i);
        if (i >= json.len or json[i] != ':') return;
        i += 1;
        i = skipWs_(json, i);
        const num_start = i;
        while (i < json.len and json[i] >= '0' and json[i] <= '9') i += 1;
        if (i == num_start) return; // malformed
        const count = std.fmt.parseInt(u32, json[num_start..i], 10) catch return;
        _ = try state.learned.put(key, count);
        i = skipWs_(json, i);
        if (i >= json.len) return;
        if (json[i] == ',') {
            i += 1;
            continue;
        } else if (json[i] == '}') {
            break;
        } else {
            return; // malformed
        }
    }
}

fn skipWs_(json: []const u8, start: usize) usize {
    var i = start;
    while (i < json.len and (json[i] == ' ' or json[i] == '\n' or json[i] == '\r' or json[i] == '\t')) i += 1;
    return i;
}

fn destroy(self: *Converter) void {
    const state = self.cast(State);
    state.deinit();
    self.allocator.destroy(state);
    self.allocator.destroy(self);
}

const vtable = &Converter.VTable{ .convert = convert, .destroy = destroy, .learn = learn, .learn_choice = learnChoice };

pub fn make(allocator: std.mem.Allocator) !*Converter {
    // Parse the embedded dictionary into owned, sorted word slices.
    var lines = std.mem.splitScalar(u8, dict_bytes, '\n');
    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(allocator);
    while (lines.next()) |line| {
        var w = line;
        while (w.len > 0 and (w[w.len - 1] == '\r' or w[w.len - 1] == ' ')) w = w[0 .. w.len - 1];
        if (w.len == 0) continue;
        list.append(allocator, try allocator.dupe(u8, w)) catch break;
    }
    const words = try list.toOwnedSlice(allocator);
    std.mem.sort([]const u8, words, {}, wordLessThan);
    // State must live on the heap: `Converter.data` outlives this function,
    // so a stack-local `State` would leave `data` dangling after `make` returns.
    const state = try allocator.create(State);
    state.* = .{
        .words = words,
        .learned = std.StringHashMap(u32).init(allocator),
        .possessives = std.StringHashMap([]const u8).init(allocator),
        .allocator = allocator,
    };
    errdefer {
        state.deinit();
        allocator.destroy(state);
    }
    const conv = try allocator.create(Converter);
    errdefer allocator.destroy(conv);
    conv.* = .{
        .name = "English",
        .vtable = vtable,
        .data = state,
        .allocator = allocator,
    };
    return conv;
}

fn wordLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

// ---------------------------------------------------------------------------
// Tests: full dictionary + prefix completion + user learning + JSON round-trip.
// ---------------------------------------------------------------------------

test "prefix completion over full dictionary" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "hel");
    defer out.deinit(testing.allocator);
    // The real dictionary contains hello, help, helmet, helicopter, helen, ...
    try testing.expect(out.items.len > 5);
    // All candidates must share the prefix.
    for (out.items) |c| {
        try testing.expect(std.mem.startsWith(u8, c.text, "hel"));
        try testing.expectEqual(Candidate.Kind.completion, c.kind);
    }
    // Scores are non-increasing (sorted best-first).
    for (out.items[1..], 0..) |c, idx| {
        try testing.expect(out.items[idx].score >= c.score);
    }
}

test "empty input returns ranked candidates" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "");
    defer out.deinit(testing.allocator);
    try testing.expect(out.items.len > 0);
    try testing.expect(out.items.len <= MAX_CANDIDATES);
}

test "no match yields no candidates" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "qqqq");
    defer out.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "learning boosts a word's rank" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    // Learn "zoo" many times so its boost (+5 each) dominates the length prior
    // over shorter z-words like "z" (99.5) and "za" (99).
    var i: u32 = 0;
    while (i < 50) : (i += 1) conv.learn("zoo");
    var out = try conv.convert(testing.allocator, "z");
    defer out.deinit(testing.allocator);
    // "zoo" (98.5 + 250 = 348.5) must now be the top candidate for "z".
    // Compare by content: 0.17's expectEqual compares slices by pointer,
    // and candidate text is a heap-duplicated dictionary word.
    try testing.expectEqualStrings("zoo", out.items[0].text);
}

test "learned frequencies serialize and deserialize (JSON round-trip)" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    conv.learn("hello");
    conv.learn("hello");
    conv.learn("hello");
    conv.learn("world");
    const json = try serializeLearned(conv, testing.allocator);
    defer testing.allocator.free(json);

    var conv2 = try make(testing.allocator);
    defer conv2.destroy();
    try deserializeLearned(conv2, json);
    const state2 = conv2.cast(State);
    try testing.expectEqual(@as(u32, 3), state2.learned.get("hello").?);
    try testing.expectEqual(@as(u32, 1), state2.learned.get("world").?);

    // The deserialized map must reproduce the same ranking boost.
    var out = try conv2.convert(testing.allocator, "h");
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("hello", out.items[0].text);
}

test "deserializeLearned handles empty and spaced objects" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    try deserializeLearned(conv, "{}");
    const state = conv.cast(State);
    try testing.expectEqual(@as(usize, 0), state.learned.count());
    try deserializeLearned(conv, "{ \"a\" : 7 , \"b\" : 2 }");
    try testing.expectEqual(@as(u32, 7), state.learned.get("a").?);
    try testing.expectEqual(@as(u32, 2), state.learned.get("b").?);
}

test "possessive recovery: ws -> w's" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "ws");
    defer out.deinit(testing.allocator);
    // `ws` *is* a dictionary word (plural of "w"), but nobody types it meaning
    // that; the possessive reading must win.
    try testing.expectEqualStrings("w's", out.items[0].text);
    // The plain word must still be reachable.
    var found_plain = false;
    for (out.items) |c| {
        if (std.mem.eql(u8, c.text, "ws")) found_plain = true;
    }
    try testing.expect(found_plain);
}

test "possessive recovery for longer stems" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "everyones");
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("everyone's", out.items[0].text);
    // Repeated converts must not duplicate or dangle (cached in State).
    var out2 = try conv.convert(testing.allocator, "everyones");
    defer out2.deinit(testing.allocator);
    try testing.expectEqualStrings("everyone's", out2.items[0].text);
}

test "contraction table: dont -> don't" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    var out = try conv.convert(testing.allocator, "dont");
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("don't", out.items[0].text);
}

test "contraction table: irregular forms" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "im", .want = "I'm" },
        .{ .input = "ive", .want = "I've" },
        .{ .input = "ill", .want = "ill" }, // excluded: plain word dominates
        .{ .input = "wont", .want = "won't" },
        .{ .input = "yall", .want = "y'all" },
        .{ .input = "oclock", .want = "o'clock" },
    };
    for (cases) |c| {
        var out = try conv.convert(testing.allocator, c.input);
        defer out.deinit(testing.allocator);
        try testing.expectEqualStrings(c.want, out.items[0].text);
    }
}

test "apostrophe demoted when the plain word is meant" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    // `its`, `cats`, `his` are real words whose plain reading dominates: the
    // plain word must stay first, with the apostrophe form just below it.
    const cases = [_][]const u8{ "its", "cats", "his" };
    for (cases) |input| {
        var out = try conv.convert(testing.allocator, input);
        defer out.deinit(testing.allocator);
        var plain_idx: ?usize = null;
        var apostrophe_idx: ?usize = null;
        for (out.items, 0..) |c, idx| {
            if (std.mem.eql(u8, c.text, input)) plain_idx = idx;
            if (std.mem.indexOfScalar(u8, c.text, '\'') != null) apostrophe_idx = idx;
        }
        try testing.expect(plain_idx != null);
        try testing.expect(apostrophe_idx != null);
        try testing.expect(plain_idx.? < apostrophe_idx.?);
    }
}

test "apostrophe candidate is not duplicated" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    // `thats` -> `that's` from both the table and the possessive rule.
    var out = try conv.convert(testing.allocator, "thats");
    defer out.deinit(testing.allocator);
    var seen: usize = 0;
    for (out.items) |c| {
        if (std.mem.eql(u8, c.text, "that's")) seen += 1;
    }
    try testing.expectEqual(@as(usize, 1), seen);
}

test "learning promotes the demoted apostrophe form" {
    const testing = std.testing;
    var conv = try make(testing.allocator);
    defer conv.destroy();
    // `its` starts below the plain word; enough committed selections of
    // `it's` must flip the order.
    var i: u32 = 0;
    while (i < 50) : (i += 1) conv.learnChoice("its", "it's");
    var out = try conv.convert(testing.allocator, "its");
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("it's", out.items[0].text);
}
