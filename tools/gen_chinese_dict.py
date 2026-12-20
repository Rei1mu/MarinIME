#!/usr/bin/env python3
"""Build src/dict/chinese.txt and src/language/syllables.zig from upstream data.

Why a generator instead of a hand-written table: the built-in dictionary used to
be 458 literals inside chinese.zig, which is why `wo` returned two words and `ni`
returned six. A real IME needs tens of thousands of entries, and hand-maintaining
that in Zig source is not a thing anyone should do.

Three upstream sources, all MIT-licensed, cached under tools/upstream/:

  pinyin-data/pinyin.txt        U+XXXX: pīn,yīn  # 字   -> character readings
  phrase-pinyin-data/pinyin.txt 词: pīn yīn            -> phrase readings
  jieba/dict.txt                词 freq 词性           -> real word frequencies

The frequency source matters more than it looks. pinyin-data is sorted by code
point, so without jieba the first candidate for `shi` would be 尸 (U+5C38) rather
than 是 (the most frequent character in the language). Every candidate list is
ordered by this number.

Output format, one entry per line, tab separated:

    pinyin<TAB>text<TAB>freq<TAB>initials

`pinyin` is lowercase ASCII, tones stripped, syllables joined without spaces
(ü becomes v, so 女 is `nv`). Multi-reading characters produce one line per
reading, which is what makes both `xing` and `hang` reach 行.

`initials` is the first letter of every syllable — `nihao` -> `nh`. It is
computed here, not in Zig, because the upstream phrase data already knows where
the syllable boundaries are (`nǐ hǎo` arrives space-separated). Splitting a
joined string back into syllables in Zig would be guesswork with a 420-entry
syllable table; using the boundaries the source gives us is exact. This is what
makes 简拼 (`nh` -> 你好, `ws` -> 我是) possible at all.

Rows are sorted by (first letter, second letter, compact length, pinyin,
-frequency, text). chinese.zig depends on that order: it builds its lookup
buckets by walking the array once and recording where each key starts and ends,
so an unsorted file silently breaks every lookup instead of failing loudly.

Run:  python tools/gen_chinese_dict.py
"""

import os
import sys
import unicodedata
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.join(ROOT, "tools", "upstream")
DICT_OUT = os.path.join(ROOT, "src", "dict", "chinese.txt")
SYL_OUT = os.path.join(ROOT, "src", "language", "syllables.zig")

SOURCES = {
    "single.txt": "https://raw.githubusercontent.com/mozillazg/pinyin-data/master/pinyin.txt",
    "phrase.txt": "https://raw.githubusercontent.com/mozillazg/phrase-pinyin-data/master/pinyin.txt",
    "jieba.txt": "https://raw.githubusercontent.com/fxsjy/jieba/master/jieba/dict.txt",
    "rime-base.yaml": "https://raw.githubusercontent.com/iDvel/rime-ice/main/cn_dicts/base.dict.yaml",
}

# Why rime-ice is the primary phrase source and jieba only supplies character
# frequencies: jieba's counts come from news text, where 你好 scores 725 while
# 南海 scores 2087 - so `nh` would offer 南海 before 你好, and 我是 is not a
# "word" at all. rime-ice is a hand-tuned IME dictionary: 你好 332885,
# 南海 141530, and 我是 500692 exists. The frequency scale that matters for an
# input method is how often people *type* a word, not how often a newspaper
# prints it.
RIME_MIN_WEIGHT = 1000

# Entries no upstream source carries, but the test suite (and real typing)
# depends on. They go through `best` like everything else so the file stays
# sorted - appending them by hand at the end of chinese.txt puts them out of
# order, and chinese.zig's bucket index assumes sorted input.
#
# 这样不好吧 was hand-appended once and silently vanished on the next
# regeneration, which turned a passing test into `index out of bounds` on an
# empty candidate list. Anything added here must also stay a valid reading for
# the syllable splitter (every syllable in syllables.zig).
EXTRA_ROWS = [
    ("zheyangbuhaoba", "这样不好吧", 50000, "zybhb"),
]

# Longest reading we accept. protocol.zig allows 96 bytes; anything past 24
# characters is not a word anyone types, and it only slows the DP down.
MAX_PINYIN = 24
# Phrase length bounds. Single characters come from pinyin-data instead.
MIN_PHRASE = 2
MAX_PHRASE = 8

# CJK Unified Ideographs. The rest of pinyin-data is extension blocks full of
# characters nobody types; keeping them would bury real candidates under 屍/尸
# style noise with zero frequency.
CJK_LO = 0x4E00
CJK_HI = 0x9FFF


def strip_tone(s):
    """'nǚ' -> 'nv', 'shì' -> 'shi'. NFD then drop combining marks, but keep
    the diaeresis as `v` because that is the key a pinyin IME expects."""
    d = unicodedata.normalize("NFD", s)
    out = []
    i = 0
    while i < len(d):
        ch = d[i]
        if ch == "u" and i + 1 < len(d) and d[i + 1] == "\u0308":
            out.append("v")
            i += 2
            continue
        if unicodedata.combining(ch):
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out).lower()


def is_ascii_letters(s):
    return s and all("a" <= c <= "z" for c in s)


def fetch(name):
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, name)
    if not os.path.exists(path):
        print(f"  downloading {name} ...", flush=True)
        urllib.request.urlretrieve(SOURCES[name], path)
    return path


def read_single(path):
    """U+4E00: yī  # 一   ->  { '一': ['yi'] }"""
    table = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            head, _, comment = line.partition("#")
            code, _, readings = head.partition(":")
            code = code.strip()
            if not code.startswith("U+"):
                continue
            try:
                cp = int(code[2:], 16)
            except ValueError:
                continue
            if cp < CJK_LO or cp > CJK_HI:
                continue
            ch = chr(cp)
            out = []
            for r in readings.split(","):
                py = strip_tone(r.strip())
                if is_ascii_letters(py) and len(py) <= MAX_PINYIN:
                    out.append(py)
            if out:
                table[ch] = out
    return table


def read_phrase(path):
    """词: pīn yīn   ->  { '你好': [('nihao', ['ni','hao'])] }"""
    table = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            word, sep, reading = line.partition(":")
            if not sep:
                continue
            word = word.strip()
            if not (MIN_PHRASE <= len(word) <= MAX_PHRASE):
                continue
            if any(ord(c) < 0x3000 for c in word):
                continue  # punctuation, latin, digits
            syls = [strip_tone(x) for x in reading.split()]
            if not syls or not all(is_ascii_letters(s) for s in syls):
                continue
            joined = "".join(syls)
            if len(joined) > MAX_PINYIN:
                continue
            table.setdefault(word, []).append((joined, syls))
    return table


def read_freq(path):
    """词 freq 词性  ->  { '是': 796991 }"""
    table = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            parts = line.split()
            if len(parts) < 2:
                continue
            word = parts[0]
            try:
                n = int(parts[1])
            except ValueError:
                continue
            # jieba lists both cases of latin words; only Chinese matters here.
            if any(ord(c) < 0x3000 for c in word):
                continue
            table[word] = max(table.get(word, 0), n)
    return table


def read_rime(path, min_weight):
    """词<TAB>pīn yīn<TAB>weight -> [(词, 'pinyin', ['pīn','yīn'], weight)]

    The body starts after the `...` line that closes the YAML header. Entries
    below `min_weight` are dropped: 543k rows is a 16 MB file and most of the
    tail is names of villages and companies nobody types.
    """
    rows = []
    in_body = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("..."):
                in_body = True
                continue
            if not in_body:
                continue
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                continue
            word = parts[0].strip()
            try:
                weight = int(parts[2])
            except ValueError:
                continue
            if weight < min_weight:
                continue
            if not (MIN_PHRASE <= len(word) <= MAX_PHRASE):
                continue
            if any(ord(c) < 0x3000 for c in word):
                continue
            syls = [strip_tone(x) for x in parts[1].split()]
            if not syls or not all(is_ascii_letters(s) for s in syls):
                continue
            joined = "".join(syls)
            if len(joined) > MAX_PINYIN:
                continue
            rows.append((word, joined, syls, weight))
    return rows


def main():
    print("reading upstream data ...", flush=True)
    single = read_single(fetch("single.txt"))
    phrase = read_phrase(fetch("phrase.txt"))
    freq = read_freq(fetch("jieba.txt"))
    rime = read_rime(fetch("rime-base.yaml"), RIME_MIN_WEIGHT)
    print(f"  characters: {len(single)}   rime phrases: {len(rime)}   "
          f"phrase-data: {len(phrase)}   char frequencies: {len(freq)}")

    # (pinyin, text, weight, initials) with de-duplication. The same pinyin+text
    # pair can arrive from several sources; the highest weight wins.
    best = {}
    syllables = set()

    for ch, readings in single.items():
        f = freq.get(ch, 0)
        for i, py in enumerate(readings):
            syllables.add(py)
            # pinyin-data lists a character's readings primary-first. A rarer
            # secondary reading must not inherit the character's full frequency,
            # or 见's scarcely-used `xiàn` (see U+89C1: jiàn,xiàn) would carry
            # 见's whole count and outrank the everyday 先 for `xian`. Discount
            # every reading after the first.
            f_read = f if (i == 0 or f < 4) else f // 4
            # A single character's reading is one syllable by definition, so
            # the abbreviation is just its first letter.
            key = (py, ch)
            if key not in best or f_read > best[key][0]:
                best[key] = (f_read, py[0])

    # rime-ice first: its weights are tuned for typing, so it wins every
    # collision with the generic phrase data.
    for word, joined, syls, weight in rime:
        for s in syls:
            syllables.add(s)
        key = (joined, word)
        if key not in best or weight > best[key][0]:
            best[key] = (weight, "".join(s[0] for s in syls))

    # phrase-pinyin-data fills the gaps (mostly idioms and 儿化 forms rime omits).
    for word, readings in phrase.items():
        f = freq.get(word, 0)
        for joined, syls in readings:
            for s in syls:
                syllables.add(s)
            key = (joined, word)
            if key in best:
                continue
            best[key] = (f, "".join(s[0] for s in syls))

    # Hand-maintained entries, merged last so they win every collision with the
    # generated data (`best` is keyed by (pinyin, text) and this assignment
    # overwrites).
    for py, text, n, initials in EXTRA_ROWS:
        best[(py, text)] = (n, initials)

    def sort_key(item):
        (py, text), (n, _ini) = item
        # The layout chinese.zig indexes: first letter, second letter, length.
        c1 = py[0]
        c2 = py[1] if len(py) >= 2 else "\0"
        return (c1, c2, len(py), py, -n, text)

    rows = sorted(best.items(), key=sort_key)
    print(f"  entries: {len(rows)}   syllables: {len(syllables)}")

    os.makedirs(os.path.dirname(DICT_OUT), exist_ok=True)
    with open(DICT_OUT, "w", encoding="utf-8", newline="\n") as f:
        for (py, text), (n, initials) in rows:
            f.write(f"{py}\t{text}\t{n}\t{initials}\n")
    print(f"wrote {DICT_OUT}  ({os.path.getsize(DICT_OUT)} bytes)")

    # Longest first: the syllable splitter does greedy longest-match, so the
    # table order is part of the contract, not a cosmetic choice.
    ordered = sorted(syllables, key=lambda s: (-len(s), s))
    with open(SYL_OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write("//! Generated by tools/gen_chinese_dict.py - do not edit by hand.\n")
        f.write("//!\n")
        f.write("//! Every syllable the pinyin input method must recognise, derived from the\n")
        f.write("//! same upstream data as the dictionary so the two can never disagree about\n")
        f.write("//! what a legal syllable is. Sorted longest-first: the splitter in chinese.zig\n")
        f.write("//! is a greedy longest-match and depends on this order.\n")
        f.write(f"pub const count: usize = {len(ordered)};\n\n")
        f.write("pub const all = [_][]const u8{\n")
        for i in range(0, len(ordered), 10):
            chunk = ordered[i:i + 10]
            f.write("    " + " ".join(f'"{s}",' for s in chunk) + "\n")
        f.write("};\n")
    print(f"wrote {SYL_OUT}  ({len(ordered)} syllables)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
