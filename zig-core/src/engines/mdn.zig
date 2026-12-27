//! MDN Web Docs Search API v1 adapter (`https://developer.mozilla.org/api/v1/search`).
//! Free, CDN-cached, keyless JSON API for Web/JS/TS/CSS/HTML/HTTP/DOM documentation (en-US & ja).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const MdnDoc = struct {
    mdn_url: []const u8 = "",
    title: []const u8 = "",
    summary: []const u8 = "",
};

const MdnResponse = struct {
    documents: []const MdnDoc = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const locale = if (is_japanese) "ja" else "en-US";
    const encoded = try common.urlEncode(arena, req.query);
    const url = try std.fmt.allocPrint(
        arena,
        "https://developer.mozilla.org/api/v1/search?q={s}&locale={s}&page=1",
        .{ encoded, locale },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.mdn, err);

    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .mdn,
            .kind = .rate_limited,
            .detail = "MDN HTTP 429",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status == 400) {
        return .{ .err = .{
            .engine = .mdn,
            .kind = .empty,
            .detail = "MDN HTTP 400",
            .http_status = 400,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .mdn,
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
            .engine = .mdn,
            .kind = .empty,
            .detail = "0 MDN documents matched",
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
    const parsed = std.json.parseFromSlice(MdnResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.documents) |doc| {
        if (out.items.len >= limit) break;
        if (doc.mdn_url.len == 0 or doc.title.len == 0) continue;

        const full_url = if (std.mem.startsWith(u8, doc.mdn_url, "http://") or std.mem.startsWith(u8, doc.mdn_url, "https://"))
            try arena.dupe(u8, doc.mdn_url)
        else
            try std.fmt.allocPrint(arena, "https://developer.mozilla.org{s}", .{doc.mdn_url});

        const title_clean = try common.collapseWhitespace(arena, doc.title);
        const summary_clean = try common.collapseWhitespace(arena, doc.summary);

        try out.append(arena, .{
            .url = full_url,
            .title = title_clean,
            .content = summary_clean,
            .engine = .mdn,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses MDN v1 search JSON and constructs absolute URLs" {
    const sample =
        \\{"documents":[
        \\  {"mdn_url":"/en-US/docs/Web/API/Fetch_API","title":"Fetch API","summary":"The Fetch API provides an interface for fetching resources."}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample, 10);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://developer.mozilla.org/en-US/docs/Web/API/Fetch_API", items[0].url);
    try std.testing.expectEqualStrings("Fetch API", items[0].title);
}
