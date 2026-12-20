//! Unified converter interface for all three languages.
//!
//! Zig has no runtime polymorphism, so the shared interface is a small
//! trait: a `Converter` value carries an opaque state pointer plus a vtable
//! of function pointers filled in by each language module. The TUI tester
//! (and later the TSF service) holds a `*Converter` and calls `convert`,
//! which dispatches at runtime across English / Chinese / Japanese.
const std = @import("std");

/// A single conversion candidate. UTF-8 throughout.
pub const Candidate = struct {
    text: []const u8, // output text, e.g. "hello" or "你好"
    reading: []const u8, // input reading (pinyin / romaji); may be ""
    score: f32, // higher is better
    kind: Kind,
    /// The candidate already accounts for the reading's half-typed tail: it
    /// completed the syllable the user was still spelling (`hewoz` → 和我在).
    /// The adapter appends the tail to every other candidate's commit, so it
    /// must not do that here — the letters are already in `text`.
    tail_done: bool = false,
    /// The candidate came out of the *user* dictionary — the user committed
    /// exactly this text for this reading before. Shift+digit deletes such a
    /// candidate and refuses to touch anything else, so the distinction has
    /// to survive the trip to the adapter.
    user_word: bool = false,

    pub const Kind = enum { completion, word, sentence, direct, stub };
};

/// Runtime-dispatchable converter. Language modules populate `vtable` and `data`.
pub const Converter = struct {
    name: []const u8,
    vtable: *const VTable,
    data: ?*anyopaque = null, // language-specific state (type-erased)
    allocator: std.mem.Allocator, // owns `data`

    pub const VTable = struct {
        convert: *const fn (self: *Converter, allocator: std.mem.Allocator, input: []const u8, out: *std.ArrayList(Candidate)) error{OutOfMemory}!void,
        destroy: *const fn (self: *Converter) void,
        /// Optional user-learning hook: record a chosen word so it ranks
        /// higher next time. Null for languages that do not learn.
        learn: ?*const fn (self: *Converter, word: []const u8) void = null,
        /// Optional: record that `reading` was committed as `text`, so that
        /// exact pair ranks higher next time. This is the hook the Chinese
        /// converter uses to build its user dictionary; a raw commit (the
        /// reading itself) is filtered out by the implementation.
        learn_choice: ?*const fn (self: *Converter, reading: []const u8, text: []const u8) void = null,
    };

    /// Run conversion, returning a caller-owned list of candidates.
    /// The caller must `deinit` the returned list with the same allocator.
    pub fn convert(self: *Converter, allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(Candidate) {
        var out = std.ArrayList(Candidate).empty;
        errdefer out.deinit(allocator);
        try self.vtable.convert(self, allocator, input, &out);
        return out;
    }

    /// Free the language state and this Converter itself.
    pub fn destroy(self: *Converter) void {
        self.vtable.destroy(self);
    }

    /// Record a user selection so the converter can boost this word's future
    /// ranking. A no-op for converters whose vtable has no learn hook.
    pub fn learn(self: *Converter, word: []const u8) void {
        if (self.vtable.learn) |f| f(self, word);
    }

    /// Record that `reading` was committed as `text`. A no-op for converters
    /// with no `learn_choice` hook.
    pub fn learnChoice(self: *Converter, reading: []const u8, text: []const u8) void {
        if (self.vtable.learn_choice) |f| f(self, reading, text);
    }

    /// Down-cast the opaque state to a concrete type.
    pub inline fn cast(self: *Converter, comptime T: type) *T {
        return @ptrCast(@alignCast(self.data.?));
    }
};
