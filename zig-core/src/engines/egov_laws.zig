//! Japan Digital Agency e-Gov Laws API v2 adapter (`https://laws.e-gov.go.jp/api/2/keyword`).
//! Free, keyless official Japanese statutory law search.
//! The API answers 0 hits with HTTP 404 and body code "404001". Any other 404 is a failure.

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

/// `/keyword` answers with `items`, `/laws` with `laws`.
const EgovResponse = struct {
    items: ?[]const EgovItem = null,
    laws: ?[]const EgovItem = null,
};

const EgovError = struct {
    code: []const u8,
};

/// The API ANDs words over statute text, and queries of three or more words almost never match.
const max_keyword_terms = 2;

/// Joins the first `max_terms` words with single ASCII spaces. U+3000 also separates words.
fn firstTerms(arena: std.mem.Allocator, query: []const u8, max_terms: usize) ![]u8 {
    const ascii_spaced = try std.mem.replaceOwned(u8, arena, query, "\u{3000}", " ");
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, ascii_spaced, " \t\r\n");
    var count: usize = 0;
    while (it.next()) |term| : (count += 1) {
        if (count == max_terms) break;
        if (count > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, term);
    }
    return out.toOwnedSlice(arena);
}

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    if (lawName(req.query)) |name| {
        const url = try std.fmt.allocPrint(arena, "https://laws.e-gov.go.jp/api/2/laws?law_title={s}&limit=5&response_format=json", .{try common.urlEncode(arena, name)});
        const outcome = try fetch(arena, req, url);
        if (outcome == .ok or outcome.err.kind != .empty) return outcome;
    }
    const encoded = try common.urlEncode(arena, try firstTerms(arena, req.query, max_keyword_terms));
    const limit = @min(@max(req.max_results, 10), 15);
    return fetch(arena, req, try std.fmt.allocPrint(
        arena,
        "https://laws.e-gov.go.jp/api/2/keyword?keyword={s}&limit={d}&sentences_limit=1&sentence_text_size=160&response_format=json",
        .{ encoded, limit },
    ));
}

/// The word of the query that is the name of a law, such as 労働基準法 or 道路交通法施行令.
fn lawName(query: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |ascii_word| {
        var parts = std.mem.splitSequence(u8, ascii_word, "\u{3000}");
        while (parts.next()) |word| {
            for ([_][]const u8{ "法", "法律", "法施行令", "法施行規則" }) |ending| {
                // 方法 and 手法 are not laws, and neither is a single character.
                if (std.mem.endsWith(u8, word, ending) and word.len >= 6 and
                    !std.mem.endsWith(u8, word, "方法") and !std.mem.endsWith(u8, word, "手法") and !std.mem.endsWith(u8, word, "製法")) return word;
            }
        }
    }
    return null;
}

fn fetch(arena: std.mem.Allocator, req: types.SearchRequest, url: []const u8) !types.EngineOutcome {
    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.egov_laws, err);

    return outcomeFromResponse(arena, resp);
}

fn outcomeFromResponse(arena: std.mem.Allocator, resp: http.HttpResponse) !types.EngineOutcome {
    if (resp.status == 404 and isNoMatchBody(arena, resp.body)) {
        return .{ .err = .{
            .engine = .egov_laws,
            .kind = .empty,
            .detail = "0 e-Gov laws matched (code 404001)",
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

    const items = parseJson(arena, resp.body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParserBroken => return .{ .err = .{
            .engine = .egov_laws,
            .kind = .parser_broken,
            .detail = "unexpected e-Gov response shape",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
        } },
    };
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

fn isNoMatchBody(arena: std.mem.Allocator, body: []const u8) bool {
    const parsed = std.json.parseFromSlice(EgovError, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    return std.mem.eql(u8, parsed.value.code, "404001");
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) error{ OutOfMemory, ParserBroken }![]types.RawResult {
    const parsed = std.json.parseFromSlice(EgovResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParserBroken,
    };

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.items orelse parsed.value.laws orelse return error.ParserBroken) |it| {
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

fn testResponse(arena: std.mem.Allocator, status: u16, body: []const u8) !http.HttpResponse {
    return .{ .status = status, .final_url = &.{}, .body = try arena.dupe(u8, body), .elapsed_ms = 1 };
}

test "only the documented no-match body makes a 404 empty" {
    var arena_owner = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    const no_match = try outcomeFromResponse(arena, try testResponse(arena, 404,
        \\{"code":"404001","message":"取得結果が０件です。"}
    ));
    try std.testing.expectEqual(types.EngineErrorKind.empty, no_match.err.kind);

    for ([_][]const u8{ "<html>Not Found</html>", "", "{\"code\":\"404002\"}" }) |body| {
        const outcome = try outcomeFromResponse(arena, try testResponse(arena, 404, body));
        try std.testing.expectEqual(types.EngineErrorKind.network, outcome.err.kind);
    }
}

test "an unreadable e-Gov 200 is parser_broken, not empty" {
    var arena_owner = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();
    for ([_][]const u8{ "<html></html>", "{\"message\":\"x\"}" }) |body| {
        const outcome = try outcomeFromResponse(arena, try testResponse(arena, 200, body));
        try std.testing.expectEqual(types.EngineErrorKind.parser_broken, outcome.err.kind);
    }
}

test "e-Gov keyword keeps the leading words and splits on U+3000" {
    var arena_owner = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();
    try std.testing.expectEqualStrings("確定申告 医療費控除", try firstTerms(arena, "確定申告　医療費控除  対象", max_keyword_terms));
    try std.testing.expectEqualStrings("労働基準法", try firstTerms(arena, " 労働基準法 ", max_keyword_terms));
}

test "a law named in the query is found" {
    const t = std.testing;
    try t.expectEqualStrings("労働基準法", lawName("労働基準法 年次有給休暇").?);
    try t.expectEqualStrings("道路交通法施行令", lawName("反則金　道路交通法施行令").?);
    for ([_][]const u8{ "確定申告 方法", "法 改正", "データ分析手法", "消費税 計算" }) |query| try t.expect(lawName(query) == null);
}
