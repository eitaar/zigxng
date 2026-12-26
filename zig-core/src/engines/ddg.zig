//! DuckDuckGo Search adapter via first-party `d.js` endpoint (Bing v7 upstream, zero-Chrome).
//! Step 1: GET `https://duckduckgo.com/?q=...&kl=...&ia=web` to extract the signed `links.duckduckgo.com/d.js?...`
//!         preload URL (including fresh `vqd` token and region params).
//! Step 2: GET that exact `d.js` URL with `Referer: https://duckduckgo.com/` and browser `Sec-Fetch-*` headers.
//! Step 3: Parse organic results from `DDG.pageLayout.load('d',[...]);` using `std.json.Value`.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const guard = @import("../guard.zig");
const common = @import("engines.zig");

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const kl = if (is_japanese) "jp-jp" else "us-en";
    const lang_hdr = if (is_japanese)
        "Accept-Language: ja,en-US;q=0.8,en;q=0.6"
    else
        "Accept-Language: en-US,en;q=0.9";

    const period: []const u8 = switch (req.time_range) {
        .any => "",
        .day => "&df=d",
        .week => "&df=w",
        .month => "&df=m",
        .year => "&df=y",
    };
    const init_url = try std.fmt.allocPrint(
        arena,
        "https://duckduckgo.com/?q={s}&kl={s}&ia=web{s}",
        .{ encoded, kl, period },
    );

    var cookie_hdr: []const u8 = req.cookie_header orelse "";
    var collected_cookies: std.ArrayList([]const u8) = .empty;

    const init_headers = [_][]const u8{lang_hdr};
    const init_resp = http.get(arena, init_url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
        .impersonate = true,
        .headers = &init_headers,
    }) catch |err| return common.mapHttpError(.ddg, err);

    if (init_resp.set_cookies.len > 0) {
        for (init_resp.set_cookies) |sc| try collected_cookies.append(arena, sc);
        cookie_hdr = try guard.mergeSetCookies(arena, cookie_hdr, init_resp.set_cookies);
    }

    if (init_resp.status == 202 or std.mem.indexOf(u8, init_resp.body, "anomaly-modal") != null) {
        return .{ .err = .{ .engine = .ddg, .kind = .blocked, .detail = "DDG anomaly-modal challenge", .http_status = init_resp.status, .elapsed_ms = init_resp.elapsed_ms } };
    }
    if (init_resp.status == 429) {
        return .{ .err = .{ .engine = .ddg, .kind = .rate_limited, .detail = "DDG HTTP 429", .http_status = 429, .elapsed_ms = init_resp.elapsed_ms, .retry_after_sec = @max(init_resp.retry_after_sec, 60) } };
    }
    if (init_resp.status != 200) {
        return .{ .err = .{ .engine = .ddg, .kind = .network, .detail = "non-200 HTTP status on init", .http_status = init_resp.status, .elapsed_ms = init_resp.elapsed_ms } };
    }

    const djs_url = extractDjsUrl(arena, init_resp.body) orelse {
        return .{ .err = .{ .engine = .ddg, .kind = .blocked, .detail = "DDG missing embedded d.js URL", .http_status = 200, .elapsed_ms = init_resp.elapsed_ms } };
    };

    const djs_headers = [_][]const u8{
        lang_hdr,
        "Referer: https://duckduckgo.com/",
        "Accept: */*",
        "Sec-Fetch-Dest: script",
        "Sec-Fetch-Mode: no-cors",
        "Sec-Fetch-Site: same-site",
    };
    const djs_resp = http.get(arena, djs_url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
        .impersonate = true,
        .headers = &djs_headers,
    }) catch |err| return common.mapHttpError(.ddg, err);

    for (djs_resp.set_cookies) |sc| try collected_cookies.append(arena, sc);

    if (djs_resp.status == 202 or djs_resp.status == 403) {
        return .{ .err = .{ .engine = .ddg, .kind = .blocked, .detail = "DDG d.js challenge (HTTP 202/403)", .http_status = djs_resp.status, .elapsed_ms = init_resp.elapsed_ms + djs_resp.elapsed_ms } };
    }
    if (djs_resp.status == 429) {
        return .{ .err = .{ .engine = .ddg, .kind = .rate_limited, .detail = "DDG d.js HTTP 429", .http_status = 429, .elapsed_ms = init_resp.elapsed_ms + djs_resp.elapsed_ms, .retry_after_sec = @max(djs_resp.retry_after_sec, 60) } };
    }
    if (djs_resp.status != 200) {
        return .{ .err = .{ .engine = .ddg, .kind = .network, .detail = "non-200 HTTP status on d.js", .http_status = djs_resp.status, .elapsed_ms = init_resp.elapsed_ms + djs_resp.elapsed_ms } };
    }

    const items = try parseDjs(arena, djs_resp.body);
    if (items.len == 0) {
        return .{ .err = .{ .engine = .ddg, .kind = .empty, .detail = "0 DDG d.js results extracted", .http_status = 200, .elapsed_ms = init_resp.elapsed_ms + djs_resp.elapsed_ms } };
    }

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = init_resp.elapsed_ms + djs_resp.elapsed_ms,
        .set_cookies = try collected_cookies.toOwnedSlice(arena),
    } };
}

pub fn extractDjsUrl(arena: std.mem.Allocator, html: []const u8) ?[]u8 {
    const prefix = "https://links.duckduckgo.com/d.js";
    const start = std.mem.indexOf(u8, html, prefix) orelse return null;
    const end = std.mem.indexOfAnyPos(u8, html, start, "\"'<> \t\r\n") orelse html.len;
    const raw = html[start..end];
    if (raw.len <= prefix.len) return null;
    return common.decodeHtmlEntities(arena, raw) catch null;
}

fn sliceBalancedArray(src: []const u8, start_bracket: usize) ?[]const u8 {
    if (start_bracket >= src.len or src[start_bracket] != '[') return null;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i = start_bracket;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (ch == '\\') {
                esc = true;
            } else if (ch == '"') {
                in_str = false;
            }
            continue;
        }
        if (ch == '"') {
            in_str = true;
        } else if (ch == '[') {
            depth += 1;
        } else if (ch == ']') {
            depth -= 1;
            if (depth == 0) return src[start_bracket .. i + 1];
        }
    }
    return null;
}

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

pub fn parseDjs(arena: std.mem.Allocator, body: []const u8) ![]types.RawResult {
    const marker = "DDG.pageLayout.load('d',";
    const mpos = std.mem.indexOf(u8, body, marker) orelse return &.{};
    const arr_start = std.mem.indexOfScalarPos(u8, body, mpos + marker.len, '[') orelse return &.{};
    const json_slice = sliceBalancedArray(body, arr_start) orelse return &.{};

    const parsed = std.json.parseFromSlice(std.json.Value, arena, json_slice, .{}) catch return &.{};
    if (parsed.value != .array) return &.{};

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.array.items) |elem| {
        if (elem != .object) continue;
        const obj = elem.object;
        const url = jsonStr(obj, "u") orelse continue;
        if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) continue;
        if (std.mem.indexOf(u8, url, "duckduckgo.com/y.js") != null) continue;

        const title_raw = jsonStr(obj, "t") orelse continue;
        const title_s = try common.stripHtmlTags(arena, title_raw);
        const title_d = try common.decodeHtmlEntities(arena, title_s);
        const title = try common.collapseWhitespace(arena, title_d);
        if (title.len == 0) continue;

        const snippet = if (jsonStr(obj, "a")) |a_raw| blk: {
            const s1 = try common.stripHtmlTags(arena, a_raw);
            const s2 = try common.decodeHtmlEntities(arena, s1);
            break :blk try common.collapseWhitespace(arena, s2);
        } else "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, url),
            .title = title,
            .content = snippet,
            .engine = .ddg,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "extracts embedded d.js URL and parses DDG.pageLayout.load results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const html = "<link rel=\"preload\" href=\"https://links.duckduckgo.com/d.js?q=zig&amp;vqd=4-123&amp;l=us-en\" as=\"script\">";
    const u = extractDjsUrl(alloc, html) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("https://links.duckduckgo.com/d.js?q=zig&vqd=4-123&l=us-en", u);

    const djs =
        \\if (DDG.pageLayout) DDG.pageLayout.load('d',[
        \\  {"a":"<b>Zig</b> is a general-purpose language &amp; toolchain.","t":"Home - <b>Zig</b>","u":"https://ziglang.org/"},
        \\  {"n":"/d.js?q=zig&s=10"}
        \\]);
    ;
    const res = try parseDjs(alloc, djs);
    try std.testing.expectEqual(@as(usize, 1), res.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", res[0].url);
    try std.testing.expectEqualStrings("Home - Zig", res[0].title);
    try std.testing.expectEqualStrings("Zig is a general-purpose language & toolchain.", res[0].content);
}
