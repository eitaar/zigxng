//! OpenAlex Works API adapter (`https://api.openalex.org/works`).
//! Free academic literature search (CC0 metadata):
//! - Omits deprecated `mailto` param (as of Feb 2026, keyless `mailto` double-charges budget).
//! - Prefers `doi` as canonical URL, falling back to `primary_location.landing_page_url` then `id`.
//! - Uses `select=` projection to minimize response payload and latency.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const OaSource = struct {
    display_name: ?[]const u8 = null,
};

const OaLocation = struct {
    landing_page_url: ?[]const u8 = null,
    source: ?OaSource = null,
};

const OaWork = struct {
    id: []const u8 = "",
    doi: ?[]const u8 = null,
    title: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    publication_date: ?[]const u8 = null,
    cited_by_count: i64 = 0,
    primary_location: ?OaLocation = null,
    /// Word -> places in the abstract.
    abstract_inverted_index: ?std.json.ArrayHashMap([]const u32) = null,
};

const OaResponse = struct {
    results: []const OaWork = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 20);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api.openalex.org/works?search={s}&per_page={d}&select=id,doi,title,display_name,publication_date,cited_by_count,primary_location,abstract_inverted_index",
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
    }) catch |err| return common.mapHttpError(.openalex, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .openalex, .kind = .rate_limited, .detail = "OpenAlex rate limit or daily budget", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = @max(resp.retry_after_sec, 60) } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .openalex, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .openalex, .kind = .empty, .detail = "0 OpenAlex works matched", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(OaResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.results) |w| {
        const title_raw = w.title orelse w.display_name orelse continue;
        if (title_raw.len == 0) continue;

        const target_url = if (w.doi) |d| blk: {
            if (d.len > 0) break :blk d;
            break :blk if (w.primary_location) |pl| (pl.landing_page_url orelse w.id) else w.id;
        } else if (w.primary_location) |pl| (pl.landing_page_url orelse w.id) else w.id;
        if (target_url.len == 0) continue;

        const venue = if (w.primary_location) |pl|
            (if (pl.source) |s| (s.display_name orelse "OpenAlex") else "OpenAlex")
        else
            "OpenAlex";

        const abstract = if (w.abstract_inverted_index) |index| try abstractStart(arena, index) else "";
        const snippet = try std.fmt.allocPrint(arena, "{s} · cited by {d}{s}{s}", .{ venue, w.cited_by_count, if (abstract.len > 0) " · " else "", abstract });

        try out.append(arena, .{
            .url = try arena.dupe(u8, target_url),
            .title = try arena.dupe(u8, title_raw),
            .content = snippet,
            .engine = .openalex,
            .position = out.items.len + 1,
            .published_date = if (w.publication_date) |pd| try arena.dupe(u8, pd) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

/// The first words of an abstract, which OpenAlex gives as places of each word.
fn abstractStart(arena: std.mem.Allocator, index: std.json.ArrayHashMap([]const u32)) ![]const u8 {
    var words: [60][]const u8 = @splat("");
    var it = index.map.iterator();
    while (it.next()) |entry| {
        for (entry.value_ptr.*) |place| {
            if (place < words.len) words[place] = entry.key_ptr.*;
        }
    }
    const joined = try std.mem.join(arena, " ", &words);
    return common.collapseWhitespace(arena, try common.stripHtmlTags(arena, joined));
}

test "parses OpenAlex works JSON and prefers DOI" {
    const sample =
        \\{"results":[
        \\  {"id":"https://openalex.org/W123","doi":"https://doi.org/10.1000/xyz","title":"Zero-Chrome Metasearch","publication_date":"2026-06-01","cited_by_count":17,"abstract_inverted_index":{"search":[1,4],"We":[0],"without":[2],"Chrome":[3]},"primary_location":{"landing_page_url":"https://example.org/p","source":{"display_name":"Systems Conf"}}}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://doi.org/10.1000/xyz", items[0].url);
    try std.testing.expectEqualStrings("Systems Conf · cited by 17 · We search without Chrome search", items[0].content);
}
