//! The words of a query that carry its meaning. Agents ask in long lists of words, and no page has them all.

const std = @import("std");

/// From this many words on, a search engine that matches words loses the subject.
pub const long_query = 8;
/// Words of the short form of a long query, and how many of them may be names.
const key_words = 7;
const key_names = 5;

const separators = " \t\r\n,;:/()[]\"'!?\u{3000}";

const stop_words = std.StaticStringMap(void).initComptime(blk: {
    @setEvalBranchQuota(4_000);
    const list = [_][]const u8{
        "a",    "an",   "the",  "of",   "and",   "or",    "vs",    "versus", "for",  "in",    "on",  "to",  "with",
        "from", "by",   "at",   "as",   "is",    "are",   "was",   "were",   "be",   "do",    "how", "did", "without",
        "what", "why",  "that", "this", "which", "it",    "its",   "into",   "via",  "using", "use", "not", "between",
        "than", "then", "no",   "non",  "your",  "their", "these", "does",   "used", "my",    "our",
    };
    var pairs: [list.len]struct { []const u8, void } = undefined;
    for (list, 0..) |word, i| pairs[i] = .{ word, {} };
    break :blk pairs;
});

pub const Words = struct {
    buf: [32][]const u8 = undefined,
    len: usize = 0,

    /// The words that carry the meaning, each once. They point into `query`.
    pub fn of(query: []const u8) Words {
        var self: Words = .{};
        var it = std.mem.tokenizeAny(u8, query, separators);
        while (it.next()) |raw| {
            const word = std.mem.trim(u8, raw, ".-");
            if (word.len < 2 or self.has(word)) continue;
            var lower: [16]u8 = undefined;
            if (word.len <= lower.len and stop_words.has(std.ascii.lowerString(&lower, word))) continue;
            if (self.len == self.buf.len) break;
            self.buf[self.len] = word;
            self.len += 1;
        }
        return self;
    }

    pub fn slice(self: *const Words) []const []const u8 {
        return self.buf[0..self.len];
    }

    fn has(self: *const Words, word: []const u8) bool {
        for (self.slice()) |known| if (std.ascii.eqlIgnoreCase(known, word)) return true;
        return false;
    }

    /// Japanese has no spaces, so its words cannot be counted.
    pub fn isLong(self: *const Words) bool {
        for (self.slice()) |word| for (word) |c| if (c >= 0x80) return false;
        return self.len >= long_query;
    }

    /// What part of the words is in the text, from 0 to 1. Endings do not count: "evaluation" is in "evaluated".
    pub fn share(self: *const Words, text: []const []const u8) f64 {
        if (self.len == 0) return 1;
        var found: usize = 0;
        for (self.slice()) |word| {
            for (text) |part| if (std.ascii.findIgnoreCase(part, stem(word)) != null) {
                found += 1;
                break;
            };
        }
        return @as(f64, @floatFromInt(found)) / @as(f64, @floatFromInt(self.len));
    }

    /// The query in few words: the names in it, and the words it starts with. People and agents put the subject
    /// first, and a name says more than any other word.
    pub fn key(self: *const Words, arena: std.mem.Allocator) ![]const u8 {
        var keep: std.StaticBitSet(32) = .empty;
        for (self.slice(), 0..) |word, i| {
            if (keep.count() < key_names and isName(word, i)) keep.set(i);
        }
        for (0..self.len) |i| {
            if (keep.count() == key_words) break;
            keep.set(i);
        }
        var chosen: std.ArrayList([]const u8) = .empty;
        var it = keep.iterator(.{});
        while (it.next()) |i| try chosen.append(arena, self.buf[i]);
        return std.mem.join(arena, " ", chosen.items);
    }
};

fn isName(word: []const u8, index: usize) bool {
    if (index > 0 and std.ascii.isUpper(word[0])) return true;
    for (word[1..]) |c| if (std.ascii.isUpper(c)) return true;
    const is_year = word.len == 4 and (std.mem.startsWith(u8, word, "19") or std.mem.startsWith(u8, word, "20"));
    return !is_year and std.mem.findAny(u8, word, "0123456789") != null;
}

fn stem(word: []const u8) []const u8 {
    for ([_][]const u8{ "ations", "ation", "ings", "ing", "ies", "ed", "es", "s" }) |ending| {
        if (word.len >= ending.len + 4 and std.ascii.endsWithIgnoreCase(word, ending)) return word[0 .. word.len - ending.len];
    }
    return word;
}

test "the words of a query, without those that say nothing" {
    const words: Words = .of("How do \"sense of agency\" and Agency differ in UX-design (2026)?");
    const expected = [_][]const u8{ "sense", "agency", "differ", "UX-design", "2026" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words.slice()) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(!words.isLong());
    try std.testing.expect(Words.of("one two three four five six seven eight").isLong());
    try std.testing.expect(!Words.of("one two three four five six seven 論文").isLong());
}

test "a long query is shortened to its names and its first words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "formal verification of page layout SMT solver Z3 accessibility properties Cassius VizAssert design rules", "formal verification page SMT Z3 Cassius VizAssert" },
        .{ "print design terms gutter bleed folio web layout borrowed 2026", "print design terms gutter bleed folio web" },
    }) |case| try std.testing.expectEqualStrings(case[1], try Words.of(case[0]).key(arena.allocator()));
}

test "share of the words in a result" {
    const words: Words = .of("evaluation of layouts by VLM");
    try std.testing.expectEqual(1, words.share(&.{ "We evaluated a VLM", "page layout" }));
    try std.testing.expectApproxEqAbs(0.33, words.share(&.{ "Layout", "" }), 0.01);
}
