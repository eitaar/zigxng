//! Google Search, read from the page that Google sends to a browser. No browser runs here.
//! Google may link its results through `/goto?url=…`, which hides the address of the page. The adapter keeps the link
//! and the host shown above the title, and `relay.zig` finds the address for the results that are worth it.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const js_runner = @import("../js_runner.zig");
const common = @import("engines.zig");
const relay = @import("relay.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const hl = if (is_japanese) "ja" else "en";
    const gl = if (is_japanese) "jp" else "us";

    const tbs: []const u8 = switch (req.time_range) {
        .any => "",
        .day => "&tbs=qdr:d",
        .week => "&tbs=qdr:w",
        .month => "&tbs=qdr:m",
        .year => "&tbs=qdr:y",
    };

    const url = try std.fmt.allocPrint(
        arena,
        "https://www.google.com/search?q={s}&hl={s}&gl={s}{s}",
        .{ encoded, hl, gl, tbs },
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
    }) catch |err| return common.mapHttpError(.google, err);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .google, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (std.mem.indexOf(u8, resp.final_url, "/sorry/") != null) {
        return .{ .err = .{ .engine = .google, .kind = .blocked, .detail = "Google /sorry/ challenge", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status == 403) {
        return .{ .err = .{ .engine = .google, .kind = .blocked, .detail = "HTTP 403", .http_status = 403, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .google, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    var items = try parseHtml(arena, resp.body);
    if (items.len > 0) {
        return .{ .ok = .{
            .results = items,
            .elapsed_ms = resp.elapsed_ms,
            .set_cookies = resp.set_cookies,
        } };
    }

    // In-process QuickJS-NG + lexbor attempt (64 MiB / 500 ms / zero network).
    if (js_runner.evaluateInProcess(arena, resp.body, resp.final_url)) |js_res| {
        items = try parseHtml(arena, js_res.html);
        if (items.len > 0) {
            return .{ .ok = .{
                .results = items,
                .elapsed_ms = resp.elapsed_ms,
                .set_cookies = if (js_res.cookies.len > 0) js_res.cookies else resp.set_cookies,
            } };
        }
    }

    if (std.mem.indexOf(u8, resp.body, "/httpservice/retry/enablejs") != null or
        std.mem.indexOf(u8, resp.body, "sg_ss") != null or
        std.mem.indexOf(u8, resp.body, "unusual traffic") != null)
    {
        return .{ .err = .{ .engine = .google, .kind = .blocked, .detail = "Google asks for a browser that runs its scripts", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    return .{ .err = .{ .engine = .google, .kind = .parser_broken, .detail = "HTTP 200 but 0 organic results extracted", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
}

const goto_path = "/goto?url=";

fn isInternalGoogleUrl(href: []const u8) bool {
    if (std.mem.startsWith(u8, href, "/url?q=") or std.mem.startsWith(u8, href, goto_path)) return false;
    if (std.mem.startsWith(u8, href, "/")) return true;
    if (std.mem.indexOf(u8, href, "google.com") != null or
        std.mem.indexOf(u8, href, "google.co.jp") != null or
        std.mem.indexOf(u8, href, "gstatic.com") != null)
    {
        return true;
    }
    return false;
}

pub fn parseHtml(arena: std.mem.Allocator, html: []const u8) ![]types.RawResult {
    const doc = lexbor.Document.parse(html) catch return &.{};
    defer doc.deinit();

    var out: std.ArrayList(types.RawResult) = .empty;

    // Strategy 1: desktop organic containers (`div.g` or `div.MjjYud` with `a[href] h3`).
    const containers = lexbor.findSelectors(arena, doc.root(), "div.g, div.MjjYud", 40) catch &.{};
    for (containers) |card| {
        const anchors = lexbor.findSelectors(arena, card, "a[href]", 8) catch &.{};
        var matched_href: ?[]const u8 = null;
        var matched_title: ?[]const u8 = null;

        for (anchors) |a| {
            const el = a.element() orelse continue;
            const href = el.attr("href") orelse continue;
            if (href.len == 0 or isInternalGoogleUrl(href)) continue;
            const h3s = lexbor.findSelectors(arena, a, "h3", 1) catch &.{};
            if (h3s.len == 0) continue;
            const title = try common.nodeText(arena, h3s[0]);
            if (title.len == 0) continue;
            matched_href = href;
            matched_title = title;
            break;
        }

        const href = matched_href orelse continue;
        const title = matched_title orelse continue;

        var url = href;
        var host: []const u8 = "";
        if (std.mem.startsWith(u8, href, goto_path)) {
            const cites = lexbor.findSelectors(arena, card, "cite", 1) catch &.{};
            if (cites.len == 0) continue;
            host = relay.hostFromCite(try common.nodeText(arena, cites[0])) orelse continue;
            url = try std.fmt.allocPrint(arena, "https://www.google.com{s}", .{href});
        }

        // Avoid duplicate extraction when `div.g` is nested inside `div.MjjYud`.
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.url, url)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;

        const snip_nodes = lexbor.findSelectors(arena, card, ".VwiC3b, .IsZvec, [data-sncf]", 1) catch &.{};
        const snippet = if (snip_nodes.len > 0)
            try common.nodeText(arena, snip_nodes[0])
        else
            "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, url),
            .host = host,
            .title = title,
            .content = snippet,
            .engine = .google,
            .position = out.items.len + 1,
        });
    }

    // Strategy 2: legacy / no-JS fallback (`div.kCrYT a[href^="/url?q="]`).
    if (out.items.len == 0) {
        const legacy = lexbor.findSelectors(arena, doc.root(), "div.kCrYT a[href]", 30) catch &.{};
        for (legacy) |a| {
            const el = a.element() orelse continue;
            const href = el.attr("href") orelse continue;
            if (!std.mem.startsWith(u8, href, "/url?q=")) continue;
            const title = try common.nodeText(arena, a);
            if (title.len == 0) continue;
            try out.append(arena, .{
                .url = try arena.dupe(u8, href),
                .title = title,
                .content = "",
                .engine = .google,
                .position = out.items.len + 1,
            });
        }
    }

    return out.toOwnedSlice(arena);
}

test "parses Google desktop organic card HTML" {
    const sample =
        \\<html><body>
        \\<div class="MjjYud"><div class="g">
        \\  <a href="https://ziglang.org/"><h3>Zig Programming Language</h3></a>
        \\  <div class="VwiC3b">Zig is a general-purpose programming language.</div>
        \\</div></div>
        \\</body></html>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseHtml(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", items[0].url);
    try std.testing.expectEqualStrings("Zig Programming Language", items[0].title);
    try std.testing.expectEqualStrings("Zig is a general-purpose programming language.", items[0].content);
}

test "a link that hides the page keeps its host" {
    const sample =
        \\<div class="MjjYud"><div class="tF2Cxc"><a href="/goto?url=CAESabc&amp;x=1"><h3>Comptime</h3>
        \\<cite>https://zig.guide<span> › language-basics › comptime</span></cite></a>
        \\<div class="VwiC3b">Values known at compile time.</div></div></div>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = try parseHtml(arena.allocator(), sample);
    try std.testing.expectEqual(1, items.len);
    try std.testing.expectEqualStrings("https://www.google.com/goto?url=CAESabc&x=1", items[0].url);
    try std.testing.expectEqualStrings("zig.guide", items[0].host);
    try std.testing.expectEqual(.google, relay.engineOf(items[0].url).?);
}
