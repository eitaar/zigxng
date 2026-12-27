//! Wikipedia MediaWiki API adapter (ja / en).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const WikiItem = struct {
    title: []const u8 = "",
    pageid: u64 = 0,
    snippet: []const u8 = "",
    timestamp: ?[]const u8 = null,
};

const WikiQuery = struct {
    search: []const WikiItem = &.{},
};

const WikiError = struct {
    code: []const u8 = "",
    info: []const u8 = "",
};

const WikiResponse = struct {
    query: ?WikiQuery = null,
    @"error": ?WikiError = null,
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const first = try fetchWiki(arena, req.query, req, is_japanese);
    if (first == .err and first.err.kind == .empty) {
        if (try relaxQuery(arena, req.query)) |relaxed| {
            return fetchWiki(arena, relaxed, req, is_japanese);
        }
    }
    return first;
}

/// Relaxes overly long/specific queries to the top 3 longest tokens (MediaWiki "any words" fallback).
/// Returns null if the query already has <= 3 tokens.
pub fn relaxQuery(allocator: std.mem.Allocator, query: []const u8) !?[]u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, query, " \t\r\n,.;:/()[]\"'　");
    while (it.next()) |tok| {
        if (tok.len < 2) continue;
        try tokens.append(allocator, tok);
    }
    if (tokens.items.len <= 3) return null;

    std.mem.sort([]const u8, tokens.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return a.len > b.len;
        }
    }.lessThan);

    const joined = try std.mem.join(allocator, " ", tokens.items[0..3]);
    return joined;
}

fn fetchWiki(
    arena: std.mem.Allocator,
    query: []const u8,
    req: types.SearchRequest,
    is_japanese: bool,
) !types.EngineOutcome {
    const lang = if (is_japanese) "ja" else "en";
    const encoded = try common.urlEncode(arena, query);
    const limit = @min(@max(req.max_results, 5), 20);
    const url = try std.fmt.allocPrint(
        arena,
        "https://{s}.wikipedia.org/w/api.php?action=query&list=search&srsearch={s}&srlimit={d}&format=json&utf8=1",
        .{ lang, encoded, limit },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = http.api_user_agent,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.wikipedia, err);

    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .wikipedia,
            .kind = .rate_limited,
            .detail = "HTTP 429",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .wikipedia, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const parsed = std.json.parseFromSlice(WikiResponse, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return .{ .err = .{ .engine = .wikipedia, .kind = .parser_broken, .detail = "invalid JSON from MediaWiki API", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    };

    if (parsed.value.@"error") |api_err| {
        const busy = std.mem.indexOf(u8, api_err.code, "busy") != null or std.mem.eql(u8, api_err.code, "ratelimited");
        return .{ .err = .{ .engine = .wikipedia, .kind = if (busy) .rate_limited else .parser_broken, .detail = api_err.code, .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = if (parsed.value.query) |q| q.search else &.{};
    if (items.len == 0) {
        return .{ .err = .{ .engine = .wikipedia, .kind = .empty, .detail = "0 results", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    var out: std.ArrayList(types.RawResult) = .empty;
    for (items, 0..) |item, idx| {
        const underscored = try arena.dupe(u8, item.title);
        std.mem.replaceScalar(u8, underscored, ' ', '_');
        const title_enc = try common.urlEncode(arena, underscored);
        const article_url = try std.fmt.allocPrint(arena, "https://{s}.wikipedia.org/wiki/{s}", .{ lang, title_enc });
        const clean_snippet = try common.stripHtmlTags(arena, item.snippet);

        try out.append(arena, .{
            .url = article_url,
            .title = item.title,
            .content = clean_snippet,
            .engine = .wikipedia,
            .position = idx + 1,
            .published_date = item.timestamp,
        });
    }

    return .{ .ok = .{
        .results = try out.toOwnedSlice(arena),
        .elapsed_ms = resp.elapsed_ms,
    } };
}

test "wikipedia relaxQuery keeps top 3 longest tokens for long queries" {
    const t = std.testing;
    const r1 = (try relaxQuery(t.allocator, "ring buffer lock free SPSC C++")).?;
    defer t.allocator.free(r1);
    try t.expectEqualStrings("buffer ring lock", r1);

    const r2 = try relaxQuery(t.allocator, "short query here");
    try t.expect(r2 == null);
}
