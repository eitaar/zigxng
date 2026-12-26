//! Qiita API v2 adapter (`https://qiita.com/api/v2/items`).
//! Free, keyless JSON API (60 req/hr unauthenticated; guarded by rolling window in `guard.zig`).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const QiitaTag = struct {
    name: []const u8 = "",
};

const QiitaItem = struct {
    title: []const u8 = "",
    url: []const u8 = "",
    body: []const u8 = "",
    updated_at: ?[]const u8 = null,
    created_at: ?[]const u8 = null,
    likes_count: i64 = 0,
    tags: []const QiitaTag = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const per_page = @min(@max(req.max_results, 6), 8);
    const url = try std.fmt.allocPrint(
        arena,
        "https://qiita.com/api/v2/items?query={s}&per_page={d}",
        .{ encoded, per_page },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.qiita, err);

    if (resp.status == 429 or resp.status == 403) {
        return .{ .err = .{
            .engine = .qiita,
            .kind = .rate_limited,
            .detail = "Qiita API rate limit (60 req/hr unauthenticated)",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 300),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .qiita,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const items = try parseJson(arena, resp.body, per_page);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .qiita,
            .kind = .empty,
            .detail = "0 Qiita items matched",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8, limit: usize) ![]types.RawResult {
    const parsed = std.json.parseFromSlice([]const QiitaItem, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value) |it| {
        if (out.items.len >= limit) break;
        if (it.url.len == 0 or it.title.len == 0) continue;

        const title_clean = try common.collapseWhitespace(arena, it.title);
        if (title_clean.len == 0) continue;

        const snippet = try buildSnippet(arena, it);
        const raw_date = it.updated_at orelse it.created_at;
        const pub_date: ?[]const u8 = if (raw_date) |pd|
            (if (pd.len >= 10) try arena.dupe(u8, pd[0..10]) else null)
        else
            null;

        try out.append(arena, .{
            .url = try arena.dupe(u8, it.url),
            .title = title_clean,
            .content = snippet,
            .engine = .qiita,
            .position = out.items.len + 1,
            .published_date = pub_date,
        });
    }
    return out.toOwnedSlice(arena);
}

fn buildSnippet(arena: std.mem.Allocator, it: QiitaItem) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    if (it.tags.len > 0) {
        try buf.append(arena, '[');
        const max_tags = @min(it.tags.len, 4);
        for (it.tags[0..max_tags], 0..) |tag, idx| {
            if (idx > 0) try buf.appendSlice(arena, ", ");
            try buf.appendSlice(arena, tag.name);
        }
        try buf.appendSlice(arena, "] ");
    }

    // Extract clean plain-text excerpt from markdown body (UTF-8 safe truncation ~220 bytes).
    const collapsed = try common.collapseWhitespace(arena, it.body);
    const trimmed = std.mem.trimStart(u8, collapsed, "#*>-` ");
    const excerpt = truncateUtf8(trimmed, 220);
    if (excerpt.len > 0) {
        try buf.appendSlice(arena, excerpt);
    } else {
        const meta = try std.fmt.allocPrint(arena, "Qiita記事 (LGTM {d})", .{it.likes_count});
        try buf.appendSlice(arena, meta);
    }
    return buf.toOwnedSlice(arena);
}

fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

test "parses Qiita v2 items JSON with tags and UTF-8 safe snippet" {
    const sample =
        \\[
        \\  {
        \\    "title": "RustでTokioを使った非同期TCPサーバー入門",
        \\    "url": "https://qiita.com/example/items/1234567890",
        \\    "updated_at": "2026-12-25T09:43:47+09:00",
        \\    "likes_count": 42,
        \\    "tags": [{"name": "Rust"}, {"name": "Tokio"}],
        \\    "body": "## 背景\n\nTokioランタイムで非同期I/Oを扱う方法を解説します。"
        \\  }
        \\]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample, 8);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://qiita.com/example/items/1234567890", items[0].url);
    try std.testing.expectEqualStrings("2026-12-25", items[0].published_date.?);
    try std.testing.expect(std.mem.startsWith(u8, items[0].content, "[Rust, Tokio] "));
    try std.testing.expect(std.mem.indexOf(u8, items[0].content, "Tokioランタイム") != null);
}
