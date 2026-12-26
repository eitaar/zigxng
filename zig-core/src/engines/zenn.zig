//! Zenn Search API adapter (`https://zenn.dev/api/search`).
//! Free, keyless JSON API for high-signal Japanese technical articles.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const ZennUser = struct {
    username: []const u8 = "",
    name: []const u8 = "",
};

const ZennArticle = struct {
    title: []const u8 = "",
    path: []const u8 = "",
    published_at: ?[]const u8 = null,
    article_type: []const u8 = "tech",
    liked_count: i64 = 0,
    body_letters_count: i64 = 0,
    user: ?ZennUser = null,
};

const ZennResponse = struct {
    articles: []const ZennArticle = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const order: []const u8 = switch (req.time_range) {
        .day, .week => "daily",
        else => "alltime",
    };
    const url = try std.fmt.allocPrint(
        arena,
        "https://zenn.dev/api/search?q={s}&order={s}&source=articles",
        .{ encoded, order },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.zenn, err);

    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .zenn,
            .kind = .rate_limited,
            .detail = "Zenn HTTP 429",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .zenn,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const limit = @min(@max(req.max_results, 10), 10);
    const items = try parseJson(arena, resp.body, limit);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .zenn,
            .kind = .empty,
            .detail = "0 Zenn articles matched",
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
    const parsed = std.json.parseFromSlice(ZennResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.articles) |art| {
        if (out.items.len >= limit) break;
        if (art.path.len == 0 or art.title.len == 0) continue;

        const full_url = if (std.mem.startsWith(u8, art.path, "http://") or std.mem.startsWith(u8, art.path, "https://"))
            try arena.dupe(u8, art.path)
        else
            try std.fmt.allocPrint(arena, "https://zenn.dev{s}", .{art.path});

        const title_clean = try common.collapseWhitespace(arena, art.title);
        if (title_clean.len == 0) continue;

        const author: []const u8 = if (art.user) |u|
            (if (u.name.len > 0) u.name else u.username)
        else
            "Zenn";
        const snippet = try std.fmt.allocPrint(
            arena,
            "Zenn {s}記事 by {s} (いいね {d}, 約{d}文字)",
            .{ art.article_type, author, art.liked_count, art.body_letters_count },
        );

        const pub_date: ?[]const u8 = if (art.published_at) |pd|
            (if (pd.len >= 10) try arena.dupe(u8, pd[0..10]) else null)
        else
            null;

        try out.append(arena, .{
            .url = full_url,
            .title = title_clean,
            .content = snippet,
            .engine = .zenn,
            .position = out.items.len + 1,
            .published_date = pub_date,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Zenn search JSON and constructs absolute URLs" {
    const sample =
        \\{"articles":[
        \\  {"title":"RustのTokioで非同期を理解する","path":"/tfutada/articles/5e87d6e7131e8e",
        \\   "published_at":"2025-12-12T21:43:17.845+09:00","article_type":"tech",
        \\   "liked_count":267,"body_letters_count":4200,"user":{"username":"tfutada","name":"TF"}}
        \\],"next_page":2}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample, 10);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://zenn.dev/tfutada/articles/5e87d6e7131e8e", items[0].url);
    try std.testing.expectEqualStrings("RustのTokioで非同期を理解する", items[0].title);
    try std.testing.expectEqualStrings("2025-12-12", items[0].published_date.?);
    try std.testing.expect(std.mem.indexOf(u8, items[0].content, "267") != null);
}
