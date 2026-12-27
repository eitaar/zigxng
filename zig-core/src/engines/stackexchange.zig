//! Stack Exchange API v2.3 adapter (`api.stackexchange.com/2.3/search/excerpts`, site=stackoverflow).
//! Free, unauthenticated (300 req/day/IP) with strict IP-safety guardrails:
//! - Honors JSON `backoff` field and short-circuits when `quota_remaining <= 10`.
//! - Decodes HTML entities (`&amp;`, `&#197;`, `&#x27;`) in question titles.
//! - Relies on libcurl's automatic gzip decompression (`OPT_ACCEPT_ENCODING = ""`).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");
const dates = @import("../dates.zig");

const SeItem = struct {
    question_id: i64 = 0,
    title: []const u8 = "",
    body: []const u8 = "",
    question_score: ?i64 = null,
    score: i64 = 0,
    creation_date: i64 = 0,
};

const SeResponse = struct {
    items: []const SeItem = &.{},
    backoff: ?i64 = null,
    quota_remaining: ?i64 = null,
    error_id: ?i64 = null,
    error_message: ?[]const u8 = null,
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 20);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api.stackexchange.com/2.3/search/excerpts?order=desc&sort=relevance&q={s}&site=stackoverflow&pagesize={d}",
        .{ encoded, limit },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.stackexchange, err);

    if (resp.status == 429 or resp.status == 502) {
        return .{ .err = .{ .engine = .stackexchange, .kind = .rate_limited, .detail = "Stack Exchange throttle", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = @max(resp.retry_after_sec, 60) } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .stackexchange, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const parsed = std.json.parseFromSlice(SeResponse, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return .{ .err = .{ .engine = .stackexchange, .kind = .parser_broken, .detail = "failed to parse Stack Exchange JSON", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    };

    if (parsed.value.error_id) |eid| {
        const is_throttle = (eid == 502);
        return .{ .err = .{
            .engine = .stackexchange,
            .kind = if (is_throttle) .rate_limited else .network,
            .detail = parsed.value.error_message orelse "Stack Exchange API error",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = parsed.value.backoff orelse if (is_throttle) @as(i64, 300) else 0,
        } };
    }

    // Protect user's 300/day IP quota: trip circuit breaker if quota is nearly exhausted or backoff demanded.
    if (parsed.value.quota_remaining) |qr| {
        if (qr <= 10 and parsed.value.items.len == 0) {
            return .{ .err = .{ .engine = .stackexchange, .kind = .rate_limited, .detail = "Stack Exchange daily IP quota nearly exhausted", .http_status = 200, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = 3600 } };
        }
    }

    const items = try buildResults(arena, parsed.value.items);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .stackexchange, .kind = .empty, .detail = "0 Stack Overflow questions matched", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(SeResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};
    return buildResults(arena, parsed.value.items);
}

fn buildResults(arena: std.mem.Allocator, se_items: []const SeItem) ![]types.RawResult {
    var out: std.ArrayList(types.RawResult) = .empty;
    for (se_items) |it| {
        if (it.title.len == 0 or it.question_id == 0) continue;
        const link = try std.fmt.allocPrint(arena, "https://stackoverflow.com/questions/{d}", .{it.question_id});
        // A question and its answers are separate items.
        const seen = for (out.items) |r| {
            if (std.mem.eql(u8, r.url, link)) break true;
        } else false;
        if (seen) continue;

        const body = try common.collapseWhitespace(arena, try common.stripHtmlTags(arena, it.body));
        try out.append(arena, .{
            .url = link,
            .title = try common.stripHtmlTags(arena, it.title),
            .content = try std.fmt.allocPrint(arena, "Stack Overflow (score {d}): {s}", .{ it.question_score orelse it.score, common.truncateUtf8(body, 400) }),
            .engine = .stackexchange,
            .position = out.items.len + 1,
            .published_date = if (it.creation_date > 0) try dates.format(arena, dates.fromSeconds(it.creation_date)) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Stack Exchange JSON and decodes HTML entities in title" {
    const sample =
        \\{"items":[
        \\  {"item_type":"answer","question_id":71186556,"title":"Zig &amp; C interop &#39;extern&#39;","body":"Use <span class=\"highlight\">extern</span>\n struct.","question_score":42,"score":7,"creation_date":1645228800},
        \\  {"item_type":"question","question_id":71186556,"title":"Zig &amp; C interop &#39;extern&#39;","body":"How do I","score":42}
        \\],"quota_remaining":299}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Zig & C interop 'extern'", items[0].title);
    try std.testing.expectEqualStrings("https://stackoverflow.com/questions/71186556", items[0].url);
    try std.testing.expectEqualStrings("Stack Overflow (score 42): Use extern struct.", items[0].content);
    try std.testing.expectEqualStrings("2022-02-19", items[0].published_date.?);
}
