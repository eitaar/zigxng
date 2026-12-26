//! Europe PMC REST Search API adapter (`https://www.ebi.ac.uk/europepmc/webservices/rest/search`).
//! Free biomedical, clinical, and life-sciences literature search (PubMed/PMC/preprints).
//! Uses `resultType=core` to retrieve abstracts; treats HTTP 429/503 as rate_limited (120s cooldown).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const EpmcResult = struct {
    id: []const u8 = "",
    source: []const u8 = "MED",
    doi: ?[]const u8 = null,
    title: ?[]const u8 = null,
    abstractText: ?[]const u8 = null,
    journalTitle: ?[]const u8 = null,
    pubYear: ?[]const u8 = null,
    firstPublicationDate: ?[]const u8 = null,
};

const EpmcResultList = struct {
    result: []const EpmcResult = &.{},
};

const EpmcResponse = struct {
    errCode: ?i64 = null,
    resultList: ?EpmcResultList = null,
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const limit = @min(@max(req.max_results, 10), 15);
    const url = try std.fmt.allocPrint(
        arena,
        "https://www.ebi.ac.uk/europepmc/webservices/rest/search?query={s}&format=json&pageSize={d}&resultType=core",
        .{ encoded, limit },
    );

    const headers = [_][]const u8{"Accept: application/json"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = "ZigXNG/0.1 (+https://github.com/zigxng)",
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.europepmc, err);

    if (resp.status == 429 or resp.status == 503) {
        return .{ .err = .{
            .engine = .europepmc,
            .kind = .rate_limited,
            .detail = "Europe PMC rate limit / 503 cooldown",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
            .retry_after_sec = @max(resp.retry_after_sec, 120),
        } };
    }
    if (resp.status != 200) {
        return .{ .err = .{
            .engine = .europepmc,
            .kind = .network,
            .detail = "non-200 HTTP status",
            .http_status = resp.status,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    const items = try parseJson(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .europepmc,
            .kind = .empty,
            .detail = "0 Europe PMC articles matched",
            .http_status = 200,
            .elapsed_ms = resp.elapsed_ms,
        } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
    } };
}

fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

pub fn parseJson(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const parsed = std.json.parseFromSlice(EpmcResponse, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};

    if (parsed.value.errCode != null) return &.{};
    const list = if (parsed.value.resultList) |rl| rl.result else return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (list) |r| {
        const title_raw = r.title orelse continue;
        if (title_raw.len == 0) continue;

        const target_url = if (r.doi) |d| blk: {
            if (d.len > 0) {
                if (std.mem.startsWith(u8, d, "http://") or std.mem.startsWith(u8, d, "https://")) {
                    break :blk try arena.dupe(u8, d);
                }
                break :blk try std.fmt.allocPrint(arena, "https://doi.org/{s}", .{d});
            }
            if (r.id.len == 0) continue;
            break :blk try std.fmt.allocPrint(arena, "https://europepmc.org/article/{s}/{s}", .{ r.source, r.id });
        } else blk: {
            if (r.id.len == 0) continue;
            break :blk try std.fmt.allocPrint(arena, "https://europepmc.org/article/{s}/{s}", .{ r.source, r.id });
        };

        const title_stripped = try common.stripHtmlTags(arena, title_raw);
        const title_clean = try common.collapseWhitespace(arena, title_stripped);

        const content = if (r.abstractText) |abs| blk: {
            const stripped = try common.stripHtmlTags(arena, abs);
            const collapsed = try common.collapseWhitespace(arena, stripped);
            break :blk truncateUtf8(collapsed, 360);
        } else blk: {
            const j = r.journalTitle orelse "Europe PMC";
            const y = r.pubYear orelse "";
            if (y.len > 0) {
                break :blk try std.fmt.allocPrint(arena, "{s} ({s})", .{ j, y });
            }
            break :blk try arena.dupe(u8, j);
        };

        const pub_date = r.firstPublicationDate orelse r.pubYear;

        try out.append(arena, .{
            .url = target_url,
            .title = title_clean,
            .content = content,
            .engine = .europepmc,
            .position = out.items.len + 1,
            .published_date = if (pub_date) |pd| try arena.dupe(u8, pd) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Europe PMC core JSON with DOI preference and fallback URL" {
    const sample =
        \\{"hitCount":2,"resultList":{"result":[
        \\  {"id":"41111111","source":"MED","doi":"10.1038/s41586-026-0001","title":"CRISPR-Cas9 <i>in vivo</i> editing","abstractText":"<h4>Background</h4>Gene editing clinical outcomes.","pubYear":"2026","firstPublicationDate":"2026-10-19"},
        \\  {"id":"PMC9999999","source":"PMC","title":"mRNA lipid nanoparticle review","journalTitle":"Nature Reviews","pubYear":"2025"}
        \\]}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseJson(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("https://doi.org/10.1038/s41586-026-0001", items[0].url);
    try std.testing.expectEqualStrings("CRISPR-Cas9 in vivo editing", items[0].title);
    try std.testing.expectEqualStrings("BackgroundGene editing clinical outcomes.", items[0].content);
    try std.testing.expectEqualStrings("https://europepmc.org/article/PMC/PMC9999999", items[1].url);
    try std.testing.expectEqualStrings("Nature Reviews (2025)", items[1].content);
}
