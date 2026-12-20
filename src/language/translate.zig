//! Built-in Chinese → English / Japanese gloss table.
//!
//! Offline by design: the candidate window shows a translation the instant the
//! user types, and a network round trip per keystroke is not an option. The
//! data lives in `dict/translate.txt` and is embedded into the engine at build
//! time, so `marin_engine.exe` stays a single self-contained file.
//!
//! Layout of one row (TAB separated, `#` starts a comment):
//!
//!     我爱你 \t i love you \t 愛してる \t phr
//!
//! `pos` is a short part-of-speech tag (`n`, `v`, `adj`, `phr`, …) that the
//! window renders in front of the gloss — `phr. i love you`.
//!
//! Lookup is by the *candidate text* the converter produced, so the table
//! covers whatever the dictionaries can emit; a miss is not an error, the
//! candidate simply shows no gloss.

const std = @import("std");

const raw = @embedFile("../dict/translate.txt");

pub const Entry = struct {
    en: []const u8,
    ja: []const u8,
    pos: []const u8,
};

pub const Table = struct {
    map: std.StringHashMapUnmanaged(Entry) = .{},
    allocator: std.mem.Allocator,
    /// The embedded file is static, so the slices above point straight into
    /// it — no per-entry copy, no allocation beyond the hash map itself.
    pub fn init(allocator: std.mem.Allocator) Table {
        var self = Table{ .allocator = allocator };
        self.load();
        return self;
    }

    fn load(self: *Table) void {
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \r");
            if (line.len == 0 or line[0] == '#') continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const zh = cols.next() orelse continue;
            const en = cols.next() orelse continue;
            const ja = cols.next() orelse continue;
            const pos = cols.next() orelse "";
            if (zh.len == 0 or en.len == 0) continue;
            // First row for a headword wins: the table is ordered by
            // importance, so an earlier row is the better gloss.
            const gop = self.map.getOrPut(self.allocator, zh) catch continue;
            if (gop.found_existing) continue;
            gop.value_ptr.* = .{ .en = en, .ja = ja, .pos = pos };
        }
    }

    pub fn deinit(self: *Table) void {
        self.map.deinit(self.allocator);
    }

    pub fn lookup(self: *const Table, text: []const u8) ?Entry {
        return self.map.get(text);
    }

    pub fn count(self: *const Table) usize {
        return self.map.count();
    }
};

test "the embedded table parses and answers the obvious words" {
    var t = Table.init(std.testing.allocator);
    defer t.deinit();
    try std.testing.expect(t.count() > 100);
    const e = t.lookup("我爱你").?;
    try std.testing.expectEqualStrings("i love you", e.en);
    try std.testing.expectEqualStrings("愛してる", e.ja);
    try std.testing.expectEqualStrings("phr", e.pos);
    // A miss is not an error.
    try std.testing.expect(t.lookup("这是不可能收录的一个词") == null);
    // Single characters are covered too, because a single-syllable reading
    // lists characters rather than words.
    try std.testing.expect(t.lookup("水") != null);
}
