//! DBLP Publication Search API v1 adapter (`https://api.dblp.org/v1/search/publ/api`).
//! Free computer science bibliography search (uses dedicated 2026 api.dblp.org host, bypassing Anubis PoW).
//! Handles polymorphic `info.ee` (string or array) and omitted `hits.hit` on 0 results safely.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 15);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api.dblp.org/v1/search/publ/api?q={s}&format=json&h={d}&c=0&app=zigxng",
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
    }) catch |err| return common.mapHttpError(.dblp, err);

    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .dblp,
            .kind = .rate_limited,
            .detail = "DBLP HTTP 429 rate limit",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .dblp,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .dblp,
            .kind = .empty,
            .detail = "0 DBLP publications matched",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

fn getStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn extractEeUrl(info: std.json.ObjectMap) ?[]const u8 {
    const val = info.get("ee") orelse return null;
    return switch (val) {
        .string => |s| if (s.len > 0) s else null,
        .array => |arr| blk: {
            for (arr.items) |elem| {
                if (elem == .string and elem.string.len > 0) break :blk elem.string;
            }
            break :blk null;
        },
        else => null,
    };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, body, .{}) catch return &.{};
    if (parsed.value != .object) return &.{};

    const result_val = parsed.value.object.get("result") orelse return &.{};
    if (result_val != .object) return &.{};
    const hits_val = result_val.object.get("hits") orelse return &.{};
    if (hits_val != .object) return &.{};
    const hit_arr_val = hits_val.object.get("hit") orelse return &.{};
    if (hit_arr_val != .array) return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (hit_arr_val.array.items) |hit_val| {
        if (hit_val != .object) continue;
        const info_val = hit_val.object.get("info") orelse continue;
        if (info_val != .object) continue;
        const info = info_val.object;

        const title_raw = getStringField(info, "title") orelse continue;
        const target_url = extractEeUrl(info) orelse getStringField(info, "url") orelse continue;

        const decoded_title = try common.decodeHtmlEntities(arena, title_raw);
        const clean_title = try common.collapseWhitespace(arena, decoded_title);

        const venue = getStringField(info, "venue") orelse "DBLP";
        const year = getStringField(info, "year") orelse "";
        const pub_type = getStringField(info, "type") orelse "";

        const content = if (year.len > 0 and pub_type.len > 0)
            try std.fmt.allocPrint(arena, "{s} ({s}) · {s}", .{ venue, year, pub_type })
        else if (year.len > 0)
            try std.fmt.allocPrint(arena, "{s} ({s})", .{ venue, year })
        else
            try arena.dupe(u8, venue);

        try out.append(arena, .{
            .url = try arena.dupe(u8, target_url),
            .title = clean_title,
            .content = content,
            .engine = .dblp,
            .position = out.items.len + 1,
            .published_date = if (year.len > 0) try arena.dupe(u8, year) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses DBLP v1 JSON with string ee, array ee, and empty hits" {
    const sample =
        \\{"result":{"hits":{"@sent":"2","hit":[
        \\  {"info":{"title":"Attention Is All You Need &amp; More.","venue":"NeurIPS","year":"2017","type":"Conference and Workshop Papers","ee":"https://doi.org/10.5555/3295222","url":"https://dblp.org/rec/conf/nips/VaswaniSPUJGKP17"}},
        \\  {"info":{"title":"FlashAttention-2","venue":"ICLR","year":"2024","ee":["https://openreview.net/forum?id=123","https://arxiv.org/abs/2307.08691"],"url":"https://dblp.org/rec/conf/iclr/Dao24"}}
        \\]}}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("https://doi.org/10.5555/3295222", items[0].url);
    try std.testing.expectEqualStrings("Attention Is All You Need & More.", items[0].title);
    try std.testing.expectEqualStrings("NeurIPS (2017) · Conference and Workshop Papers", items[0].content);
    try std.testing.expectEqualStrings("https://openreview.net/forum?id=123", items[1].url);

    const empty_sample = "{\"result\":{\"hits\":{\"@sent\":\"0\",\"@total\":\"0\"}}}";
    const empty_items = try parseJson(arena.allocator(), empty_sample);
    try std.testing.expectEqual(@as(usize, 0), empty_items.len);
}
