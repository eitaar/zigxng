//! arXiv Atom 1.0 API adapter (`https://export.arxiv.org/api/query`).
//! Free, unauthenticated academic preprint search.
//! - Honors arXiv's official 1 request / 3 seconds policy (enforced in `guard.zig`).
//! - Asks a short query for papers with every word in the title, or every word in the abstract. A plain `all:` query is an
//!   OR of the words, so "attention is all you need" used to miss the paper of that name.
//! - Normalizes embedded newlines/whitespace in `<title>` and `<summary>`.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");
const Words = @import("../words.zig").Words;

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, try searchExpression(arena, req.query));
    const limit = @min(@max(req.max_results, 10), 20);
    const sort_by = if (req.time_range != .any) "submittedDate" else "relevance";
    const url = try std.fmt.allocPrint(
        arena,
        "https://export.arxiv.org/api/query?search_query={s}&start=0&max_results={d}&sortBy={s}&sortOrder=descending",
        .{ encoded, limit, sort_by },
    );

    const headers = [_][]const u8{"Accept: application/atom+xml"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = http.api_user_agent,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.arxiv, err);

    if (resp.status == 429 or resp.status == 503) {
        return .{ .err = .{ .engine = .arxiv, .kind = .rate_limited, .detail = "arXiv rate limit", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = @max(resp.retry_after_sec, 60) } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .arxiv, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseAtom(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .arxiv, .kind = .empty, .detail = "0 arXiv entries matched", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseAtom(arena: std.mem.Allocator, xml: []const u8) ![]types.RawResult {
    var out: std.ArrayList(types.RawResult) = .empty;
    var cursor: usize = 0;

    while (true) {
        const start = std.mem.indexOfPos(u8, xml, cursor, "<entry>") orelse break;
        const end = std.mem.indexOfPos(u8, xml, start + 7, "</entry>") orelse break;
        const block = xml[start + 7 .. end];
        cursor = end + 8;

        const raw_id = common.xmlTagText(block, "id") orelse continue;
        const raw_title = common.xmlTagText(block, "title") orelse continue;
        const id_trimmed = std.mem.trim(u8, raw_id, " \t\r\n");
        if (id_trimmed.len == 0) continue;

        const title_decoded = try common.decodeHtmlEntities(arena, raw_title);
        const title = try common.collapseWhitespace(arena, title_decoded);
        if (title.len == 0) continue;

        const snippet = if (common.xmlTagText(block, "summary")) |s| blk: {
            const dec = try common.decodeHtmlEntities(arena, s);
            const flat = try common.collapseWhitespace(arena, dec);
            break :blk common.truncateUtf8(flat, 400);
        } else "";

        const pub_date = if (common.xmlTagText(block, "published")) |pd|
            try arena.dupe(u8, std.mem.trim(u8, pd, " \t\r\n"))
        else
            null;

        try out.append(arena, .{
            .url = try arena.dupe(u8, id_trimmed),
            .title = title,
            .content = snippet,
            .engine = .arxiv,
            .position = out.items.len + 1,
            .published_date = pub_date,
        });
    }
    return out.toOwnedSlice(arena);
}

/// No abstract has all words of a long query, so there it is enough to have some: arXiv puts the papers with the most
/// of them first.
fn searchExpression(arena: std.mem.Allocator, query: []const u8) ![]const u8 {
    // Words that describe the search, not the paper, and words that arXiv does not index.
    const ignored = [_][]const u8{ "paper", "papers", "arxiv", "pdf", "all", "you" };
    const query_words: Words = .of(query);
    var in_title: std.ArrayList(u8) = .empty;
    var in_abstract: std.ArrayList(u8) = .empty;
    var words: usize = 0;
    next: for (query_words.slice()) |word| {
        if (words == 10) break;
        for (ignored) |w| if (std.ascii.eqlIgnoreCase(w, word)) continue :next;
        for (word) |ch| if (ch >= 0x80) continue :next; // arXiv is in English.
        const joint = if (words == 0) "" else if (query_words.isLong()) " OR " else " AND ";
        try in_title.print(arena, "{s}ti:{s}", .{ joint, word });
        try in_abstract.print(arena, "{s}abs:{s}", .{ joint, word });
        words += 1;
    }
    if (words == 0) return std.fmt.allocPrint(arena, "all:{s}", .{query});
    if (query_words.isLong()) return in_abstract.items;
    return std.fmt.allocPrint(arena, "({s}) OR ({s})", .{ in_title.items, in_abstract.items });
}

test "arXiv is asked for all words of the query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const eq = std.testing.expectEqualStrings;
    try eq("(ti:attention AND ti:need) OR (abs:attention AND abs:need)", try searchExpression(arena.allocator(), "attention is all you need paper"));
    try eq("(ti:diffusion) OR (abs:diffusion)", try searchExpression(arena.allocator(), "拡散モデル 論文 diffusion"));
    try eq("all:拡散", try searchExpression(arena.allocator(), "拡散"));
    try eq(
        "abs:human OR abs:agreement OR abs:VLM OR abs:judge OR abs:page OR abs:design OR abs:viewport",
        try searchExpression(arena.allocator(), "human agreement of a VLM judge on page design and viewport paper"),
    );
}

test "parses arXiv Atom entry and normalizes whitespace" {
    const sample =
        \\<?xml version="1.0" encoding="UTF-8"?><feed xmlns="http://www.w3.org/2005/Atom">
        \\<entry>
        \\  <id>https://arxiv.org/abs/2612.00001v1</id>
        \\  <published>2026-12-20T00:00:00Z</published>
        \\  <title>Fast   Metasearch
        \\    in Zig</title>
        \\  <summary>We present   a zero-Chrome
        \\    metasearch architecture.</summary>
        \\</entry>
        \\</feed>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseAtom(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://arxiv.org/abs/2612.00001v1", items[0].url);
    try std.testing.expectEqualStrings("Fast Metasearch in Zig", items[0].title);
    try std.testing.expectEqualStrings("We present a zero-Chrome metasearch architecture.", items[0].content);
}
