//! Brave Search HTML adapter parsed via lexbor (`[data-type="web"]`).
//! Handles both direct `https://` links and Brave's `/go/v1/...` redirect links by
//! recovering clean URLs from `<cite class="snippet-url">` when non-truncated.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const js_runner = @import("../js_runner.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const period: []const u8 = switch (req.time_range) {
        .any => "",
        .day => "&tf=pd",
        .week => "&tf=pw",
        .month => "&tf=pm",
        .year => "&tf=py",
    };
    const url = try std.fmt.allocPrint(
        arena,
        "https://search.brave.com/search?q={s}&source=web{s}",
        .{ encoded, period },
    );

    const lang_hdr = if (is_japanese) "Accept-Language: ja,en-US;q=0.8,en;q=0.6" else "Accept-Language: en-US,en;q=0.9";
    const headers = [_][]const u8{lang_hdr};
    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = req.cookie_header,
        .impersonate = true,
        .headers = &headers,
    }) catch |err| return common.mapHttpError(.brave, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .brave, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403 or resp.status == 202) {
        return .{ .err = .{ .engine = .brave, .kind = .blocked, .detail = "challenge or forbidden", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .brave, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const head_len = @min(resp.body.len, 8192);
    if (std.mem.indexOf(u8, resp.body[0..head_len], "PoW") != null or
        std.mem.indexOf(u8, resp.body[0..head_len], "captcha") != null)
    {
        return .{ .err = .{ .engine = .brave, .kind = .blocked, .detail = "challenge detected", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    var items = try parseHtml(arena, resp.body);
    if (items.len == 0) {
        // Layer 3 in-process QuickJS-NG + lexbor fallback (zero Chrome).
        if (js_runner.evaluateInProcess(arena, resp.body, resp.final_url)) |js_res| {
            items = try parseHtml(arena, js_res.html);
        }
    }
    if (items.len == 0) {
        return .{ .err = .{ .engine = .brave, .kind = .parser_broken, .detail = "HTTP 200 but 0 web snippets extracted", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
        .set_cookies = resp.set_cookies,
    } };
}

/// Reconstructs a clean URL from Brave's `<cite class="snippet-url">` text, e.g.
/// `"https://en.wikipedia.org › wiki › Zig"` -> `"https://en.wikipedia.org/wiki/Zig"`.
/// Returns null if the cite is truncated (`...` or `…`) or not an HTTP(S) URL.
fn urlFromCite(arena: std.mem.Allocator, cite_text: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, cite_text, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "http://") and !std.mem.startsWith(u8, trimmed, "https://")) {
        return null;
    }
    if (std.mem.indexOf(u8, trimmed, "...") != null or std.mem.indexOf(u8, trimmed, "…") != null) {
        return null;
    }

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < trimmed.len) {
        // UTF-8 sequence for U+203A SINGLE RIGHT-POINTING ANGLE QUOTATION MARK: E2 80 BA
        if (i + 3 <= trimmed.len and trimmed[i] == 0xE2 and trimmed[i + 1] == 0x80 and trimmed[i + 2] == 0xBA) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '/') {
                try out.append(arena, '/');
            }
            i += 3;
            continue;
        }
        if (trimmed[i] == ' ') {
            i += 1;
            continue;
        }
        try out.append(arena, trimmed[i]);
        i += 1;
    }
    if (out.items.len < 10) return null;
    return try out.toOwnedSlice(arena);
}

pub fn parseHtml(arena: std.mem.Allocator, html: []const u8) ![]types.RawResult {
    const doc = lexbor.Document.parse(html) catch return &.{};
    defer doc.deinit();

    var cards = lexbor.findSelectors(arena, doc.root(), "div.snippet[data-type=\"web\"]", 40) catch &.{};
    if (cards.len == 0) {
        cards = lexbor.findSelectors(arena, doc.root(), "[data-type=\"web\"]", 40) catch &.{};
    }

    var out: std.ArrayList(types.RawResult) = .empty;
    for (cards) |card| {
        // Prefer Brave's primary result link (`a.l1[href]`), fall back to first `a[href]`.
        var links = lexbor.findSelectors(arena, card, "a.l1[href]", 2) catch &.{};
        if (links.len == 0) {
            links = lexbor.findSelectors(arena, card, "a[href]", 4) catch &.{};
        }
        if (links.len == 0) continue;

        const ln = links[0];
        const el = ln.element() orelse continue;
        const raw_href = el.attr("href") orelse continue;
        if (raw_href.len == 0) continue;

        var resolved_url: ?[]const u8 = null;
        if ((std.mem.startsWith(u8, raw_href, "http://") or std.mem.startsWith(u8, raw_href, "https://")) and
            std.mem.indexOf(u8, raw_href, "search.brave.com") == null)
        {
            resolved_url = try arena.dupe(u8, raw_href);
        } else if (std.mem.startsWith(u8, raw_href, "/go/")) {
            // Try clean reconstruction from `<cite class="snippet-url">` first; otherwise keep full redirect URL.
            const cites = lexbor.findSelectors(arena, card, "cite.snippet-url, cite", 1) catch &.{};
            if (cites.len > 0) {
                const cite_txt = try common.nodeText(arena, cites[0]);
                if (try urlFromCite(arena, cite_txt)) |clean| {
                    resolved_url = clean;
                }
            }
            if (resolved_url == null) {
                resolved_url = try std.fmt.allocPrint(arena, "https://search.brave.com{s}", .{raw_href});
            }
        }
        const final_url = resolved_url orelse continue;

        const title_nodes = lexbor.findSelectors(arena, card, ".search-snippet-title, .snippet-title, .title", 1) catch &.{};
        const title = if (title_nodes.len > 0)
            try common.nodeText(arena, title_nodes[0])
        else
            try common.nodeText(arena, ln);
        if (title.len == 0) continue;

        const snip_nodes = lexbor.findSelectors(arena, card, ".generic-snippet .content, .snippet-description, .snippet-content", 1) catch &.{};
        const snippet = if (snip_nodes.len > 0)
            try common.nodeText(arena, snip_nodes[0])
        else
            "";

        try out.append(arena, .{
            .url = final_url,
            .title = title,
            .content = snippet,
            .engine = .brave,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Brave direct and /go/v1/ snippet fixtures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fixture =
        \\<html><body><div id="results">
        \\  <div class="snippet svelte-x" data-pos="0" data-type="web">
        \\    <a href="/go/v1/abc123" class="svelte-y l1">
        \\      <cite class="snippet-url">https://ziglang.org › documentation › master</cite>
        \\      <div class="title search-snippet-title">Zig Documentation</div>
        \\    </a>
        \\    <div class="generic-snippet"><div class="content">Official Zig language reference.</div></div>
        \\  </div>
        \\  <div class="snippet" data-pos="1" data-type="web">
        \\    <a href="https://github.com/ziglang/zig" class="l1">
        \\      <div class="title">ziglang/zig</div>
        \\    </a>
        \\    <div class="generic-snippet"><div class="content">General-purpose programming language.</div></div>
        \\  </div>
        \\</div></body></html>
    ;
    const res = try parseHtml(arena.allocator(), fixture);
    try std.testing.expectEqual(@as(usize, 2), res.len);
    try std.testing.expectEqualStrings("https://ziglang.org/documentation/master", res[0].url);
    try std.testing.expectEqualStrings("Zig Documentation", res[0].title);
    try std.testing.expectEqualStrings("https://github.com/ziglang/zig", res[1].url);
}
