//! Google News RSS Search adapter (`news.google.com/rss/search`).
//! Zero-Chrome, pure HTTP RSS 2.0 XML:
//! - Uses `hl=ja&gl=JP&ceid=JP:ja` for Japanese queries and `en-US&gl=US&ceid=US:en` otherwise.
//! - Uses `when:1d` / `when:7d` / `when:1y` (omits `when:1m`, which returns empty feeds as of Dec 2026).
//! - Keeps `/rss/articles/...` opaque URLs directly without calling `batchexecute` so user IP is never 429-burned.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const q_with_time = switch (req.time_range) {
        .any => req.query,
        .day => try std.fmt.allocPrint(arena, "{s} when:1d", .{req.query}),
        .week => try std.fmt.allocPrint(arena, "{s} when:7d", .{req.query}),
        .month => try std.fmt.allocPrint(arena, "{s} when:30d", .{req.query}),
        .year => try std.fmt.allocPrint(arena, "{s} when:1y", .{req.query}),
    };
    const encoded = try common.urlEncode(arena, q_with_time);

    const locale = if (is_japanese) "hl=ja&gl=JP&ceid=JP:ja" else "hl=en-US&gl=US&ceid=US:en";
    const url = try std.fmt.allocPrint(
        arena,
        "https://news.google.com/rss/search?q={s}&{s}",
        .{ encoded, locale },
    );

    const headers = [_][]const u8{
        "Accept: application/rss+xml, application/xml;q=0.9",
        if (is_japanese) "Accept-Language: ja,en-US;q=0.8" else "Accept-Language: en-US,en;q=0.9",
    };
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .cookie_header = req.cookie_header,
        .identity = req.identity,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.google_news, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .google_news, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403 or std.mem.indexOf(u8, resp.final_url, "/sorry/") != null) {
        return .{ .err = .{ .engine = .google_news, .kind = .blocked, .detail = "Google News blocked/challenge", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .google_news, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const limit = @min(@max(req.max_results, 10), 25);
    const items = try parseRss(arena, resp.body, limit);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .google_news, .kind = .empty, .detail = "0 RSS items returned", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
        .set_cookies = resp.set_cookies,
    } };
}

pub fn parseRss(arena: std.mem.Allocator, xml: []const u8, max_items: usize) ![]types.RawResult {
    var out: std.ArrayList(types.RawResult) = .empty;
    var cursor: usize = 0;

    while (out.items.len < max_items) {
        const start = std.mem.indexOfPos(u8, xml, cursor, "<item>") orelse break;
        const end = std.mem.indexOfPos(u8, xml, start + 6, "</item>") orelse break;
        const block = xml[start + 6 .. end];
        cursor = end + 7;

        const raw_title = common.xmlTagText(block, "title") orelse continue;
        const raw_link = common.xmlTagText(block, "link") orelse continue;
        const link = std.mem.trim(u8, raw_link, " \t\r\n");
        if (link.len == 0) continue;

        const decoded_title = try common.decodeHtmlEntities(arena, raw_title);
        const raw_source = common.xmlTagText(block, "source");
        const source_name = if (raw_source) |s| try common.decodeHtmlEntities(arena, s) else "";

        // Google News RSS suffixes titles with ` - <Publisher>`. Strip it cleanly when present.
        var clean_title: []const u8 = decoded_title;
        if (source_name.len > 0) {
            const suffix = try std.fmt.allocPrint(arena, " - {s}", .{source_name});
            if (std.mem.endsWith(u8, clean_title, suffix)) {
                clean_title = std.mem.trimEnd(u8, clean_title[0 .. clean_title.len - suffix.len], " ");
            }
        }

        const pub_date = if (common.xmlTagText(block, "pubDate")) |pd|
            try arena.dupe(u8, std.mem.trim(u8, pd, " \t\r\n"))
        else
            null;

        try out.append(arena, .{
            .url = try arena.dupe(u8, link),
            .title = clean_title,
            .content = source_name,
            .host = sourceHost(block),
            .engine = .google_news,
            .position = out.items.len + 1,
            .published_date = pub_date,
        });
    }

    return out.toOwnedSlice(arena);
}

/// `<source url="https://www.nikkei.com">` names the site, which the link of the item hides.
fn sourceHost(item: []const u8) []const u8 {
    const marker = "<source url=\"";
    const start = (std.mem.indexOf(u8, item, marker) orelse return "") + marker.len;
    const end = std.mem.indexOfScalarPos(u8, item, start, '"') orelse return "";
    const url = item[start..end];
    const scheme = std.mem.indexOf(u8, url, "://") orelse return "";
    const host = url[scheme + 3 ..];
    return host[0 .. std.mem.indexOfScalar(u8, host, '/') orelse host.len];
}

test "parses Google News RSS item and strips publisher suffix" {
    const sample =
        \\<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel>
        \\<item>
        \\  <title>Zig 0.17 Released &amp; Benchmarked - Tech News</title>
        \\  <link>https://news.google.com/rss/articles/CBMiTest123</link>
        \\  <pubDate>Sat, 26 Dec 2026 09:00:00 GMT</pubDate>
        \\  <source url="https://technews.example">Tech News</source>
        \\</item>
        \\</channel></rss>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseRss(arena.allocator(), sample, 10);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Zig 0.17 Released & Benchmarked", items[0].title);
    try std.testing.expectEqualStrings("https://news.google.com/rss/articles/CBMiTest123", items[0].url);
    try std.testing.expectEqualStrings("Tech News", items[0].content);
    try std.testing.expectEqualStrings("technews.example", items[0].host);
}
