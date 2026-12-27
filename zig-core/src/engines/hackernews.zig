//! Hacker News Algolia Search API adapter (`hn.algolia.com/api/v1/search`).
//! Free, unauthenticated JSON API (10,000 req/hr/IP).
//! - Falls back to `https://news.ycombinator.com/item?id=<objectID>` when `url` is absent/null (Ask HN).
//! - Keeps `hitsPerPage` compact (<=20) to avoid `children[]` payload bloat.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const HnHit = struct {
    objectID: []const u8 = "",
    title: ?[]const u8 = null,
    url: ?[]const u8 = null,
    author: ?[]const u8 = null,
    points: ?i64 = null,
    num_comments: ?i64 = null,
    created_at: ?[]const u8 = null,
};

const HnResponse = struct {
    hits: []const HnHit = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 20);
    const endpoint = if (req.time_range == .day or req.time_range == .week)
        "https://hn.algolia.com/api/v1/search_by_date"
    else
        "https://hn.algolia.com/api/v1/search";

    const url = try std.fmt.allocPrint(
        arena,
        "{s}?query={s}&tags=story&hitsPerPage={d}",
        .{ endpoint, encoded, limit },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.hackernews, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .hackernews, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .hackernews, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .hackernews, .kind = .empty, .detail = "0 HN stories matched", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(HnResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.hits) |hit| {
        const title = hit.title orelse continue;
        if (title.len == 0) continue;

        const target_url = if (hit.url) |u| blk: {
            if (u.len > 0) break :blk try arena.dupe(u8, u);
            break :blk try std.fmt.allocPrint(arena, "https://news.ycombinator.com/item?id={s}", .{hit.objectID});
        } else try std.fmt.allocPrint(arena, "https://news.ycombinator.com/item?id={s}", .{hit.objectID});

        const pts = hit.points orelse 0;
        const cmts = hit.num_comments orelse 0;
        const author = hit.author orelse "hn";
        const snippet = try std.fmt.allocPrint(arena, "Hacker News: {d} points, {d} comments by {s}", .{ pts, cmts, author });

        try out.append(arena, .{
            .url = target_url,
            .title = try arena.dupe(u8, title),
            .content = snippet,
            .engine = .hackernews,
            .position = out.items.len + 1,
            .published_date = if (hit.created_at) |d| try arena.dupe(u8, d) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses HN Algolia hits with Ask HN fallback URL" {
    const sample =
        \\{"hits":[
        \\  {"objectID":"101","title":"Zig 0.17","url":"https://ziglang.org/","author":"alice","points":420,"num_comments":88,"created_at":"2026-12-01T10:00:00Z"},
        \\  {"objectID":"202","title":"Ask HN: Best Zig metasearch?","author":"bob","points":50,"num_comments":12}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", items[0].url);
    try std.testing.expectEqualStrings("https://news.ycombinator.com/item?id=202", items[1].url);
}
