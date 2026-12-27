//! Mwmbl Search API v2 adapter (`https://api.mwmbl.org/api/v2/search/`).
//! Free, open-source, non-profit web search index with clean JSON output.
//! Note: trailing slash on `/api/v2/search/` is required (omitting returns 301).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const MwmblItem = struct {
    url: []const u8 = "",
    title: []const u8 = "",
    content: []const u8 = "",
};

const MwmblResponse = struct {
    results: []const MwmblItem = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api.mwmbl.org/api/v2/search/?q={s}",
        .{encoded},
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.mwmbl, err);

    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .mwmbl,
            .kind = .rate_limited,
            .detail = "Mwmbl HTTP 429 rate limit",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .mwmbl,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const limit = @min(@max(req.max_results, 10), 20);
    const items = try parseJson(arena, resp.body, limit);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .mwmbl,
            .kind = .empty,
            .detail = "0 Mwmbl results",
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
    const parsed = std.json.parseFromSlice(MwmblResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.results) |item| {
        if (out.items.len >= limit) break;
        const clean_url = std.mem.trim(u8, item.url, " \t\r\n");
        if (clean_url.len == 0) continue;

        const title_clean = try common.collapseWhitespace(arena, item.title);
        if (title_clean.len == 0) continue;

        const stripped = try common.stripHtmlTags(arena, item.content);
        const content_clean = try common.collapseWhitespace(arena, stripped);

        try out.append(arena, .{
            .url = try arena.dupe(u8, clean_url),
            .title = title_clean,
            .content = content_clean,
            .engine = .mwmbl,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Mwmbl v2 JSON and cleans newlines and em tags" {
    const sample =
        \\{"query":"zig","number_of_results":2,"results":[
        \\  {"url":"https://ziglang.org/","title":"Home \n Zig Programming Language","content":"<em>Zig</em> is a general-purpose programming language.","engine":"mwmbl","score":1.0},
        \\  {"url":"https://ziglang.org/learn/","title":"Learn Zig","content":"","engine":"mwmbl","score":0.9}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample, 10);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", items[0].url);
    try std.testing.expectEqualStrings("Home Zig Programming Language", items[0].title);
    try std.testing.expectEqualStrings("Zig is a general-purpose programming language.", items[0].content);
}
