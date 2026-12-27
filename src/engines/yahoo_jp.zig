//! Yahoo! JAPAN Search HTML adapter parsed via lexbor (`div.sw-Card.Algo`).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const period: []const u8 = switch (req.time_range) {
        .any => "",
        .day => "&vd=d",
        .week => "&vd=w",
        .month => "&vd=m1",
        .year => "&vd=y",
    };
    const url = try std.fmt.allocPrint(
        arena,
        "https://search.yahoo.co.jp/search?p={s}&ei=UTF-8{s}",
        .{ encoded, period },
    );

    const headers = [_][]const u8{"Accept-Language: ja,en-US;q=0.8,en;q=0.6"};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .cookie_header = req.cookie_header,
        .identity = req.identity,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.yahoo_jp, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .yahoo_jp, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403) {
        return .{ .err = .{ .engine = .yahoo_jp, .kind = .blocked, .detail = "HTTP 403", .http_status = 403, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .yahoo_jp, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseHtml(arena, resp.body);
    if (items.len == 0) {
        if (std.mem.indexOf(u8, resp.body, "一致する情報は見つかりませんでした") != null) {
            return .{ .err = .{ .engine = .yahoo_jp, .kind = .empty, .detail = "0 organic results", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
        }
        return .{ .err = .{ .engine = .yahoo_jp, .kind = .parser_broken, .detail = "HTTP 200 but 0 sw-Card.Algo items extracted", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
        .set_cookies = resp.set_cookies,
    } };
}

pub fn parseHtml(arena: std.mem.Allocator, html: []const u8) ![]types.RawResult {
    const doc = lexbor.Document.parse(html) catch return &.{};
    defer doc.deinit();

    const cards = lexbor.findSelectors(arena, doc.root(), "div.sw-Card.Algo", 30) catch return &.{};
    var out: std.ArrayList(types.RawResult) = .empty;

    for (cards) |card| {
        const links = lexbor.findSelectors(arena, card, "a.sw-Card__titleInner[href]", 1) catch &.{};
        const link_node = if (links.len > 0) links[0] else blk: {
            const fb = lexbor.findSelectors(arena, card, ".sw-Card__title a[href]", 1) catch &.{};
            if (fb.len > 0) break :blk fb[0];
            continue;
        };
        const el = link_node.element() orelse continue;
        const href = el.attr("href") orelse continue;
        if (href.len == 0) continue;

        const title_nodes = lexbor.findSelectors(arena, link_node, ".sw-Card__titleMain", 1) catch &.{};
        const title = if (title_nodes.len > 0)
            try common.nodeText(arena, title_nodes[0])
        else
            try common.nodeText(arena, link_node);
        if (title.len == 0) continue;

        const snip_nodes = lexbor.findSelectors(arena, card, ".sw-Card__summary", 1) catch &.{};
        const snippet = if (snip_nodes.len > 0)
            try common.nodeText(arena, snip_nodes[0])
        else
            "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, href),
            .title = title,
            .content = snippet,
            .engine = .yahoo_jp,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Yahoo JAPAN sw-Card.Algo fixture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fixture =
        \\<html><body>
        \\<div class="sw-Card Algo">
        \\  <div class="sw-Card__title"><a class="sw-Card__titleInner" href="https://www.nta.go.jp/taxes/1120.htm">
        \\    <h3 class="sw-Card__titleMain">医療費控除｜国税庁</h3>
        \\  </a></div>
        \\  <p class="sw-Card__summary">医療費を支払ったときの控除手続き。</p>
        \\</div>
        \\<div class="sw-Card Ad"><a class="sw-Card__titleInner" href="https://ad.example.com">広告</a></div>
        \\</body></html>
    ;
    const res = try parseHtml(arena.allocator(), fixture);
    try std.testing.expectEqual(@as(usize, 1), res.len);
    try std.testing.expectEqualStrings("https://www.nta.go.jp/taxes/1120.htm", res[0].url);
    try std.testing.expectEqualStrings("医療費控除｜国税庁", res[0].title);
    try std.testing.expectEqualStrings("医療費を支払ったときの控除手続き。", res[0].content);
}
