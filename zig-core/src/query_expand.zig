//! Classical deterministic Query Fan-Out / Automatic Sub-Query Decomposer.
//! Zero LLM calls, zero network I/O, bounded to at most 2 sub-queries.
//!
//! Supported IR decomposition patterns:
//! 1. Comparison split (`A vs B`, `A versus B`, `A 対 B`): splits into two focused queries
//!    preserving shared prefix/suffix context words.
//! 2. Cross-language technical bridge (Japanese query containing >= 2 ASCII tech tokens):
//!    extracts the ASCII technical core so official English docs / MDN / StackExchange hit cleanly.
//! 3. Over-constrained long query (>= 5 tokens): strips conversational filler/stop words
//!    (`how to`, `tutorial`, `使い方`, `とは`, etc.) to form 1 tight core sub-query.

const std = @import("std");
const router = @import("router.zig");

pub const FanOutPlan = struct {
    sub_queries: [2][]const u8 = .{ "", "" },
    len: usize = 0,

    pub fn slice(self: *const FanOutPlan) []const []const u8 {
        return self.sub_queries[0..self.len];
    }

    fn push(self: *FanOutPlan, original: []const u8, candidate: []const u8) void {
        if (self.len >= self.sub_queries.len) return;
        const trimmed = std.mem.trim(u8, candidate, " \t\r\n");
        if (trimmed.len < 3) return;
        if (std.ascii.eqlIgnoreCase(trimmed, original)) return;
        for (self.sub_queries[0..self.len]) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, trimmed)) return;
        }
        self.sub_queries[self.len] = trimmed;
        self.len += 1;
    }
};

const stop_words = [_][]const u8{
    "how",      "to",       "what",     "is",       "are",      "the",      "a",
    "an",       "in",       "on",       "for",      "of",       "with",     "and",
    "or",       "best",     "way",      "guide",    "tutorial", "example",  "examples",
    "explained","difference","between", "compare",  "comparison",
    "使い方",     "やり方",     "方法",       "とは",       "解説",       "入門",       "まとめ",
    "比較",       "違い",       "おすすめ",     "手順",       "基本",
};

fn isStopWord(tok: []const u8) bool {
    for (stop_words) |sw| {
        if (std.ascii.eqlIgnoreCase(tok, sw)) return true;
    }
    return false;
}

fn isAsciiTechToken(tok: []const u8) bool {
    if (tok.len < 2) return false;
    var has_alpha = false;
    for (tok) |b| {
        if (b >= 0x80) return false;
        if (std.ascii.isAlphabetic(b)) has_alpha = true;
    }
    if (!has_alpha) return false;
    if (isStopWord(tok)) return false;
    return true;
}

fn isComparisonSep(tok: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tok, "vs") or
        std.ascii.eqlIgnoreCase(tok, "vs.") or
        std.ascii.eqlIgnoreCase(tok, "versus") or
        std.mem.eql(u8, tok, "対");
}

/// Generates 0..2 classical sub-queries from `query` allocated in `arena`.
/// Skips domain-scoped (`site:`) or quoted exact-phrase queries to respect user constraints.
pub fn expand(arena: std.mem.Allocator, query: []const u8) !FanOutPlan {
    var plan: FanOutPlan = .{};
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len < 5) return plan;
    if (std.mem.indexOf(u8, trimmed, "site:") != null or std.mem.indexOfScalar(u8, trimmed, '"') != null) {
        return plan;
    }

    var tokens: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n　");
    while (it.next()) |tok| {
        try tokens.append(arena, tok);
    }
    if (tokens.items.len < 2) return plan;

    // Rule 1: Comparison split (`<prefix...> <A> vs <B> <suffix...>`)
    var vs_idx: ?usize = null;
    for (tokens.items, 0..) |tok, idx| {
        if (idx > 0 and idx + 1 < tokens.items.len and isComparisonSep(tok)) {
            vs_idx = idx;
            break;
        }
    }
    if (vs_idx) |vi| {
        // Left entity is token[vi - 1], right entity is token[vi + 1];
        // tokens before (vi - 1) and after (vi + 1) act as shared context.
        var left_parts: std.ArrayList([]const u8) = .empty;
        var right_parts: std.ArrayList([]const u8) = .empty;

        for (tokens.items[0 .. vi - 1]) |ctx| {
            try left_parts.append(arena, ctx);
            try right_parts.append(arena, ctx);
        }
        try left_parts.append(arena, tokens.items[vi - 1]);
        try right_parts.append(arena, tokens.items[vi + 1]);
        for (tokens.items[vi + 2 ..]) |ctx| {
            try left_parts.append(arena, ctx);
            try right_parts.append(arena, ctx);
        }

        const q1 = try std.mem.join(arena, " ", left_parts.items);
        const q2 = try std.mem.join(arena, " ", right_parts.items);
        plan.push(trimmed, q1);
        plan.push(trimmed, q2);
        return plan;
    }

    // Rule 2: Cross-language technical bridge (Japanese query with >= 2 ASCII tech tokens)
    if (router.containsJapanese(trimmed)) {
        var ascii_parts: std.ArrayList([]const u8) = .empty;
        for (tokens.items) |tok| {
            if (isAsciiTechToken(tok) or (tok.len >= 2 and std.ascii.isDigit(tok[0]) and !router.containsJapanese(tok))) {
                try ascii_parts.append(arena, tok);
            }
        }
        if (ascii_parts.items.len >= 2) {
            const tech_core = try std.mem.join(arena, " ", ascii_parts.items);
            plan.push(trimmed, tech_core);
        }
    }

    // Rule 3: Over-constrained long query (>= 5 tokens) -> stop-word-stripped core query (max 4 terms)
    if (tokens.items.len >= 5 and plan.len < 2) {
        var core: std.ArrayList([]const u8) = .empty;
        for (tokens.items) |tok| {
            if (isStopWord(tok)) continue;
            try core.append(arena, tok);
            if (core.items.len >= 4) break;
        }
        if (core.items.len >= 2 and core.items.len < tokens.items.len) {
            const core_q = try std.mem.join(arena, " ", core.items);
            plan.push(trimmed, core_q);
        }
    }

    return plan;
}

test "splits comparison queries while preserving shared context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const p1 = try expand(arena.allocator(), "linux epoll vs io_uring");
    try std.testing.expectEqual(@as(usize, 2), p1.len);
    try std.testing.expectEqualStrings("linux epoll", p1.slice()[0]);
    try std.testing.expectEqualStrings("linux io_uring", p1.slice()[1]);

    const p2 = try expand(arena.allocator(), "Rust tokio vs async-std benchmark");
    try std.testing.expectEqual(@as(usize, 2), p2.len);
    try std.testing.expectEqualStrings("Rust tokio benchmark", p2.slice()[0]);
    try std.testing.expectEqualStrings("Rust async-std benchmark", p2.slice()[1]);
}

test "extracts ASCII tech core from Japanese mixed tech query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const p = try expand(arena.allocator(), "Rust tokio spawn 非同期 解説");
    try std.testing.expect(p.len >= 1);
    try std.testing.expectEqualStrings("Rust tokio spawn", p.slice()[0]);
}

test "compresses over-constrained long query into focused core" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const p = try expand(arena.allocator(), "how to configure systemd service restart on failure tutorial");
    try std.testing.expectEqual(@as(usize, 1), p.len);
    try std.testing.expectEqualStrings("configure systemd service restart", p.slice()[0]);
}

test "skips site-scoped and quoted queries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const p1 = try expand(arena.allocator(), "site:docs.rs tokio vs smol");
    try std.testing.expectEqual(@as(usize, 0), p1.len);

    const p2 = try expand(arena.allocator(), "\"exact phrase\" vs other");
    try std.testing.expectEqual(@as(usize, 0), p2.len);
}
