//! Marginalia Search v2 JSON API adapter (`https://api2.marginalia-search.com/search`).
//! Independent non-commercial indie/technical web index.
//! - Uses `API-Key: public` by default (zero-config free tier).
//! - Treats both HTTP 429 (`QPM Limit Exceeded`) and HTTP 503 as `rate_limited` for instant cooldown.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const MargItem = struct {
    url: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
};

const MargResponse = struct {
    results: []const MargItem = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 20);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api2.marginalia-search.com/search?query={s}&count={d}",
        .{ encoded, limit },
    );

    const api_key = if (req.marginalia_api_key) |k| (if (k.len > 0) k else "public") else "public";
    const key_hdr = try std.fmt.allocPrint(arena, "API-Key: {s}", .{api_key});
    const headers = [_][]const u8{
        "Accept: application/json",
        key_hdr,
    };
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.marginalia, err);

    if (resp.status == 429 or resp.status == 503) {
        return .{ .err = .{ .engine = .marginalia, .kind = .rate_limited, .detail = "Marginalia QPM limit exceeded", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = @max(resp.retry_after_sec, 60) } };
    }
    if (resp.status == 403 or resp.status == 401) {
        return .{ .err = .{ .engine = .marginalia, .kind = .blocked, .detail = "Marginalia API key rejected", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .marginalia, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .marginalia, .kind = .empty, .detail = "0 Marginalia results matched", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(MargResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.results) |it| {
        if (it.url.len == 0 or it.title.len == 0) continue;
        try out.append(arena, .{
            .url = try arena.dupe(u8, it.url),
            .title = try arena.dupe(u8, it.title),
            .content = try arena.dupe(u8, it.description),
            .engine = .marginalia,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Marginalia v2 JSON response" {
    const sample =
        \\{"license":"CC-BY-NC-SA 4.0","query":"zig","results":[
        \\  {"url":"https://zig.guide/","title":"zig.guide","description":"Learn Zig from scratch."}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://zig.guide/", items[0].url);
    try std.testing.expectEqualStrings("zig.guide", items[0].title);
}
