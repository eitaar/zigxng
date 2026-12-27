//! Mojeek Search HTML adapter (`https://www.mojeek.com/search`).
//! Independent UK web index parsed via lexbor (`ul.results-standard > li`).
//! - Omits `s=0` on page 1 (passing `s=0` triggers Mojeek rate-limiting).
//! - Sends `lb` / `arc` locale preferences via Cookie header (never query params).
//! - Detects ALTCHA PoW challenges as typed `blocked` for immediate circuit-breaker protection.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const url = try std.fmt.allocPrint(
        arena,
        "https://www.mojeek.com/search?q={s}&safe=0",
        .{encoded},
    );

    const locale_cookie = if (is_japanese) "lb=ja; arc=JP" else "lb=en; arc=US";
    const cookie_hdr = if (req.cookie_header) |existing|
        try std.fmt.allocPrint(arena, "{s}; {s}", .{ existing, locale_cookie })
    else
        locale_cookie;

    const lang_hdr = if (is_japanese) "Accept-Language: ja,en-US;q=0.8,en;q=0.6" else "Accept-Language: en-US,en;q=0.9";
    const headers = [_][]const u8{lang_hdr};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .cookie_header = cookie_hdr,
        .identity = req.identity,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.mojeek, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .mojeek, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403 or resp.status == 202) {
        return .{ .err = .{ .engine = .mojeek, .kind = .blocked, .detail = "Mojeek forbidden or challenge", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .mojeek, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    if (std.mem.indexOf(u8, resp.body, "altcha") != null or
        std.mem.indexOf(u8, resp.body, "/captcha/verify") != null)
    {
        return .{ .err = .{ .engine = .mojeek, .kind = .blocked, .detail = "Mojeek ALTCHA challenge (backing off)", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseHtml(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .mojeek, .kind = .empty, .detail = "HTTP 200 but 0 results-standard items", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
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

    const cards = lexbor.findSelectors(arena, doc.root(), "ul.results-standard > li", 30) catch return &.{};
    var out: std.ArrayList(types.RawResult) = .empty;

    for (cards) |card| {
        const ob_links = lexbor.findSelectors(arena, card, "a.ob[href], h2 a[href]", 1) catch &.{};
        if (ob_links.len == 0) continue;
        const el = ob_links[0].element() orelse continue;
        const href = el.attr("href") orelse continue;
        if (!std.mem.startsWith(u8, href, "http://") and !std.mem.startsWith(u8, href, "https://")) continue;

        const title_nodes = lexbor.findSelectors(arena, card, "h2 a, a.title", 1) catch &.{};
        const title = if (title_nodes.len > 0)
            try common.nodeText(arena, title_nodes[0])
        else
            try common.nodeText(arena, ob_links[0]);
        if (title.len == 0) continue;

        const snip_nodes = lexbor.findSelectors(arena, card, "p.s", 1) catch &.{};
        const snippet = if (snip_nodes.len > 0) try common.nodeText(arena, snip_nodes[0]) else "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, href),
            .title = title,
            .content = snippet,
            .engine = .mojeek,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Mojeek results-standard HTML" {
    const sample =
        \\<html><body><ul class="results-standard">
        \\  <li>
        \\    <a class="ob" href="https://ziglang.org/">ziglang.org</a>
        \\    <h2><a class="title" href="https://ziglang.org/">Zig Programming Language</a></h2>
        \\    <p class="s">Independent systems programming language.</p>
        \\  </li>
        \\</ul></body></html>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseHtml(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", items[0].url);
    try std.testing.expectEqualStrings("Zig Programming Language", items[0].title);
    try std.testing.expectEqualStrings("Independent systems programming language.", items[0].content);
}
