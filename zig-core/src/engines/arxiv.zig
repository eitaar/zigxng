//! arXiv Atom 1.0 API adapter (`https://export.arxiv.org/api/query`).
//! Free, unauthenticated academic preprint search.
//! - Honors arXiv's official 1 request / 3 seconds policy (enforced in `guard.zig`).
//! - Normalizes embedded newlines/whitespace in `<title>` and `<summary>`.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 20);
    const sort_by = if (req.time_range != .any) "submittedDate" else "relevance";
    const url = try std.fmt.allocPrint(
        arena,
        "https://export.arxiv.org/api/query?search_query=all:{s}&start=0&max_results={d}&sortBy={s}&sortOrder=descending",
        .{ encoded, limit, sort_by },
    );

    const headers = [_][]const u8{"Accept: application/atom+xml"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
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
            break :blk if (flat.len > 280) flat[0..280] else flat;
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
