//! Japan Digital Agency e-Gov Laws API v2 adapter (`https://laws.e-gov.go.jp/api/2/keyword`).
//! Free, keyless official Japanese statutory law search.
//! Note: e-Gov API v2 returns HTTP 404 with code "404001" on 0 hits (treated as `.empty`, not `.network`).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const EgovLawInfo = struct {
    law_id: []const u8 = "",
    law_num: []const u8 = "",
    promulgation_date: ?[]const u8 = null,
};

const EgovRevisionInfo = struct {
    law_title: []const u8 = "",
    category: ?[]const u8 = null,
};

const EgovSentence = struct {
    text: []const u8 = "",
};

const EgovItem = struct {
    law_info: ?EgovLawInfo = null,
    revision_info: ?EgovRevisionInfo = null,
    sentences: []const EgovSentence = &.{},
};

const EgovResponse = struct {
    items: []const EgovItem = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 15);
    const url = try std.fmt.allocPrint(
        arena,
        "https://laws.e-gov.go.jp/api/2/keyword?keyword={s}&limit={d}&sentences_limit=1&sentence_text_size=160&response_format=json",
        .{ encoded, limit },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.egov_laws, err);

    if (resp.status == 404) {
        return .{ .err = .{
            .engine = .egov_laws,
            .kind = .empty,
            .detail = "0 e-Gov laws matched (HTTP 404)",
            .http_status = 404,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }
    if (resp.status == 429) {
        return .{ .err = .{
            .engine = .egov_laws,
            .kind = .rate_limited,
            .detail = "e-Gov HTTP 429",
            .http_status = 429,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 60),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .egov_laws,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .egov_laws,
            .kind = .empty,
            .detail = "0 e-Gov laws matched",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(EgovResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.items) |it| {
        const li = it.law_info orelse continue;
        const ri = it.revision_info orelse continue;
        if (li.law_id.len == 0 or ri.law_title.len == 0) continue;

        const target_url = try std.fmt.allocPrint(arena, "https://laws.e-gov.go.jp/law/{s}", .{li.law_id});
        const title = if (li.law_num.len > 0)
            try std.fmt.allocPrint(arena, "{s}（{s}）｜e-Gov法令検索", .{ ri.law_title, li.law_num })
        else
            try std.fmt.allocPrint(arena, "{s}｜e-Gov法令検索", .{ri.law_title});

        const content = if (it.sentences.len > 0 and it.sentences[0].text.len > 0) blk: {
            const stripped = try common.stripHtmlTags(arena, it.sentences[0].text);
            break :blk try common.collapseWhitespace(arena, stripped);
        } else blk: {
            const cat = ri.category orelse "法令";
            break :blk try std.fmt.allocPrint(arena, "{s} {s}", .{ li.law_num, cat });
        };

        try out.append(arena, .{
            .url = target_url,
            .title = title,
            .content = content,
            .engine = .egov_laws,
            .position = out.items.len + 1,
            .published_date = if (li.promulgation_date) |pd| try arena.dupe(u8, pd) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses e-Gov Laws API v2 JSON and strips span tags" {
    const sample =
        \\{"total_count":1,"items":[
        \\  {"law_info":{"law_id":"340AC0000000033","law_num":"昭和四十年法律第三十三号","promulgation_date":"1965-03-31"},
        \\   "revision_info":{"law_title":"所得税法","category":"国税"},
        \\   "sentences":[{"text":"居住者が<span>医療費控除</span>の適用を受ける場合..."}]}
        \\]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://laws.e-gov.go.jp/law/340AC0000000033", items[0].url);
    try std.testing.expectEqualStrings("所得税法（昭和四十年法律第三十三号）｜e-Gov法令検索", items[0].title);
    try std.testing.expectEqualStrings("居住者が医療費控除の適用を受ける場合...", items[0].content);
}
