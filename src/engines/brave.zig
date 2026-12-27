//! Brave Search HTML adapter parsed via lexbor (`[data-type="web"]`).
//! Many links are `/go/v1/...`, pages of Brave that name the destination. The breadcrumb shown next to the
//! link cannot replace them: its parts are often headings of the page, not its path. So such a result
//! keeps the link and its host, and `destination` reads the page for the results that are worth it.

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
        .deadline = req.deadline,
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

const relay_prefix = "https://search.brave.com/go/";

pub fn isRelay(url: []const u8) bool {
    return std.mem.startsWith(u8, url, relay_prefix);
}

pub const Destination = union(enum) {
    found: []const u8,
    /// Brave answered, but did not say.
    unknown,
    /// Brave wants no more requests.
    refused: types.EngineFailure,
    failed,
};

/// Reads where a `/go/v1/...` link leads.
pub fn destination(arena: std.mem.Allocator, relay: []const u8, opts: http.FetchOpts) Destination {
    const headers = http.link_headers ++ [_][]const u8{"Referer: https://search.brave.com/"};
    var local = opts;
    local.follow_redirects = false;
    local.headers = &headers;
    const resp = http.get(arena, relay, local) catch return .failed;
    if (resp.status == 429 or resp.status == 403) return .{ .refused = .{
        .engine = .brave,
        .kind = if (resp.status == 429) .rate_limited else .blocked,
        .detail = "refused to say where a link leads",
        .http_status = resp.status,
        .retry_after_sec = resp.retry_after_sec,
    } };
    if (isWebUrl(resp.redirect_url)) return .{ .found = resp.redirect_url };
    if (resp.status != 200) return .unknown;
    return if (destinationFromPage(arena, resp.body)) |url| .{ .found = url } else .unknown;
}

fn destinationFromPage(arena: std.mem.Allocator, html: []const u8) ?[]const u8 {
    const doc = lexbor.Document.parse(html) catch return null;
    defer doc.deinit();
    const links = lexbor.findSelectors(arena, doc.root(), "a.destination[href]", 1) catch return null;
    if (links.len == 0) return null;
    const href = (links[0].element() orelse return null).attr("href") orelse return null;
    return if (isWebUrl(href)) arena.dupe(u8, href) catch null else null;
}

fn isWebUrl(url: []const u8) bool {
    return (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) and
        std.mem.indexOf(u8, url, "search.brave.com") == null;
}

/// The host in front of a breadcrumb like `https://ziglang.org › documentation › master`.
fn hostFromCite(cite: []const u8) ?[]const u8 {
    const after_scheme = if (std.mem.indexOf(u8, cite, "://")) |i| cite[i + 3 ..] else cite;
    const end = std.mem.indexOfAny(u8, after_scheme, " /") orelse after_scheme.len;
    const host = std.mem.trimEnd(u8, after_scheme[0..end], "›");
    return if (std.mem.indexOfScalar(u8, host, '.') != null) host else null;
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

        var url: []const u8 = undefined;
        var host: []const u8 = "";
        if (isWebUrl(raw_href)) {
            url = try arena.dupe(u8, raw_href);
        } else if (std.mem.startsWith(u8, raw_href, "/go/")) {
            const cites = lexbor.findSelectors(arena, card, "cite.snippet-url, cite", 1) catch &.{};
            if (cites.len == 0) continue;
            host = hostFromCite(try common.nodeText(arena, cites[0])) orelse continue;
            url = try std.fmt.allocPrint(arena, "https://search.brave.com{s}", .{raw_href});
        } else continue;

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
            .url = url,
            .host = host,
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
    try std.testing.expectEqualStrings("https://search.brave.com/go/v1/abc123", res[0].url);
    try std.testing.expectEqualStrings("ziglang.org", res[0].host);
    try std.testing.expectEqualStrings("Zig Documentation", res[0].title);
    try std.testing.expectEqualStrings("https://github.com/ziglang/zig", res[1].url);
    try std.testing.expectEqualStrings("", res[1].host);
}

test "the page behind a Brave link names the destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const page =
        \\<html><body><main><h1>Check this link before continuing</h1>
        \\<p>The link you followed is sending you to <strong class="host">www.postgresql.org</strong>:
        \\<a class="destination svelte-1" href="https://www.postgresql.org/docs/current/sql-vacuum.html">x</a></p></main></body></html>
    ;
    try std.testing.expectEqualStrings("https://www.postgresql.org/docs/current/sql-vacuum.html", destinationFromPage(arena.allocator(), page).?);
    try std.testing.expect(destinationFromPage(arena.allocator(), "<html><a href=\"/\">Return to Brave Search</a></html>") == null);
}
