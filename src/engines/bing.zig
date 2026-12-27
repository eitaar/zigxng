//! Bing Search HTML adapter parsed via lexbor (`li.b_algo`).

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const url = try std.fmt.allocPrint(
        arena,
        "https://www.bing.com/search?q={s}",
        .{encoded},
    );

    const lang_hdr = if (is_japanese) "Accept-Language: ja,en-US;q=0.8,en;q=0.6" else "Accept-Language: en-US,en;q=0.9";
    const headers = [_][]const u8{lang_hdr};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .cookie_header = req.cookie_header,
        .identity = req.identity,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.bing, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .bing, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403 or resp.status == 202) {
        return .{ .err = .{ .engine = .bing, .kind = .blocked, .detail = "challenge or forbidden", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .bing, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    if (std.mem.indexOf(u8, resp.body, "b_captcha") != null or
        std.mem.indexOf(u8, resp.body, "solve this puzzle") != null)
    {
        return .{ .err = .{ .engine = .bing, .kind = .blocked, .detail = "Bing captcha challenge", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseHtml(arena, resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .bing, .kind = .parser_broken, .detail = "HTTP 200 but 0 li.b_algo items extracted", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }
    if (looksLikeDecoySerp(req.query, items)) {
        return .{ .err = .{ .engine = .bing, .kind = .blocked, .detail = "Bing decoy/off-topic SERP detected", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
        .set_cookies = resp.set_cookies,
    } };
}

/// Detects Bing's silent bot-poisoning decoy (HTTP 200 with real `li.b_algo` items
/// for a completely unrelated random query). Checks up to the top 3 items even when
/// only 1-2 items were returned (prevents 1-item adult/unrelated decoys from slipping through).
fn looksLikeDecoySerp(query: []const u8, items: []const types.RawResult) bool {
    if (items.len == 0) return false;
    const check_n = @min(items.len, 3);
    var checked_tokens: usize = 0;
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n,.;:/()[]\"'　");
    while (it.next()) |tok| {
        if (tok.len < 3) continue;
        if (std.mem.startsWith(u8, tok, "site:")) continue;
        checked_tokens += 1;
        for (items[0..check_n]) |item| {
            if (containsIgnoreCase(item.title, tok) or
                containsIgnoreCase(item.content, tok) or
                containsIgnoreCase(item.url, tok))
            {
                return false;
            }
        }
        if (checked_tokens >= 6) break;
    }
    return checked_tokens >= 1;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn parseHtml(arena: std.mem.Allocator, html: []const u8) ![]types.RawResult {
    const doc = lexbor.Document.parse(html) catch return &.{};
    defer doc.deinit();

    const cards = lexbor.findSelectors(arena, doc.root(), "li.b_algo", 30) catch return &.{};
    var out: std.ArrayList(types.RawResult) = .empty;

    for (cards) |card| {
        const links = lexbor.findSelectors(arena, card, "h2 a[href]", 1) catch &.{};
        if (links.len == 0) continue;
        const link_node = links[0];
        const el = link_node.element() orelse continue;
        const href = el.attr("href") orelse continue;
        if (href.len == 0) continue;

        const title = try common.nodeText(arena, link_node);
        if (title.len == 0) continue;

        const snip_nodes = lexbor.findSelectors(arena, card, ".b_caption p, p.b_algoSlug, .b_algoSlug", 1) catch &.{};
        const snippet = if (snip_nodes.len > 0)
            try common.nodeText(arena, snip_nodes[0])
        else
            "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, href),
            .title = title,
            .content = snippet,
            .engine = .bing,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Bing li.b_algo fixture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fixture =
        \\<html><body><ol id="b_results">
        \\  <li class="b_algo">
        \\    <h2><a href="https://ziglang.org/">Home - Zig Programming Language</a></h2>
        \\    <div class="b_caption"><p>Zig is a general-purpose programming language.</p></div>
        \\  </li>
        \\</ol></body></html>
    ;
    const res = try parseHtml(arena.allocator(), fixture);
    try std.testing.expectEqual(@as(usize, 1), res.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", res[0].url);
    try std.testing.expectEqualStrings("Home - Zig Programming Language", res[0].title);
    try std.testing.expectEqualStrings("Zig is a general-purpose programming language.", res[0].content);

    const decoy = [_]types.RawResult{
        .{ .url = "https://list.partnero.com/", .title = "Affiliate Programs Directory", .content = "Best affiliate list", .engine = .bing, .position = 1 },
        .{ .url = "https://openaffiliate.dev/", .title = "OpenAffiliate", .content = "Directory", .engine = .bing, .position = 2 },
        .{ .url = "https://affylist.com/", .title = "AffyList", .content = "Compare 800 programs", .engine = .bing, .position = 3 },
    };
    try std.testing.expect(looksLikeDecoySerp("history of the Roman Republic", &decoy));
    try std.testing.expect(!looksLikeDecoySerp("affiliate programs directory", &decoy));
}
