//! Startpage Search adapter (Google-index privacy proxy, zero-Chrome).
//! - Forces HTTP/1.1 (`http1_only = true`), which drops Anubis PoW difficulty from 6 to 4 (256x faster).
//! - Pre-flights `GET https://www.startpage.com/` to extract the `sc` form token (solving Anubis SHA-256 PoW
//!   in pure Zig when difficulty <= 4, caching `spchal-auth` via `guard.zig`).
//! - Submits `POST https://www.startpage.com/sp/search` with `Origin`, `Referer`, and `preferences` cookie.
//! - Extracts organic Google results from embedded `UIStartpage.AppSerpWeb` JSON (`display_type == "web-google"`)
//!   using a brace-balanced JSON slice parser.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");
const guard = @import("../guard.zig");
const common = @import("engines.zig");

const AnubisChallengeInner = struct {
    id: []const u8 = "",
    randomData: []const u8 = "",
};
const AnubisRules = struct {
    difficulty: u32 = 4,
};
const AnubisPayload = struct {
    challenge: AnubisChallengeInner = .{},
    rules: AnubisRules = .{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest, is_japanese: bool) !types.EngineOutcome {
    const lang_hdr = if (is_japanese) "Accept-Language: ja,en-US;q=0.8,en;q=0.5" else "Accept-Language: en-US,en;q=0.5";

    var cookie_hdr: []const u8 = req.cookie_header orelse "";
    var collected_cookies: std.ArrayList([]const u8) = .empty;

    // Fast path: when we already have a cached `sc` session token (and `spchal-auth` cookie),
    // skip `GET /` and jump directly to `POST /sp/search` (~1.3s instead of ~4.1s).
    if (req.session_token) |cached_sc| {
        if (cached_sc.len > 0) {
            if (try tryPostSearch(arena, req, is_japanese, lang_hdr, cookie_hdr, cached_sc, &collected_cookies)) |ok_outcome| {
                return ok_outcome;
            }
        }
    }

    // Step 1 (cold / fallback): Pre-flight GET homepage on HTTP/1.1 to obtain `sc` token
    // (solving Anubis SHA-256 PoW <= difficulty 4 in pure Zig when challenged).
    const pre_headers = [_][]const u8{lang_hdr};
    var home_resp = http.get(arena, "https://www.startpage.com/", .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
        .impersonate = true,
        .http1_only = true,
        .headers = &pre_headers,
    }) catch |err| return common.mapHttpError(.startpage, err);

    if (home_resp.set_cookies.len > 0) {
        for (home_resp.set_cookies) |sc| try collected_cookies.append(arena, sc);
        cookie_hdr = try guard.mergeSetCookies(arena, cookie_hdr, home_resp.set_cookies);
    }

    if (std.mem.indexOf(u8, home_resp.body, "anubis_challenge") != null) {
        if (try solveAnubisAndPass(arena, home_resp.body, cookie_hdr, req, lang_hdr)) |pass_cookies| {
            for (pass_cookies) |pc| try collected_cookies.append(arena, pc);
            cookie_hdr = try guard.mergeSetCookies(arena, cookie_hdr, pass_cookies);
            home_resp = http.get(arena, "https://www.startpage.com/", .{
                .timeout_ms = req.timeout_ms,
                .proxy = req.proxy,
                .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
                .impersonate = true,
                .http1_only = true,
                .headers = &pre_headers,
            }) catch |err| return common.mapHttpError(.startpage, err);
            if (home_resp.set_cookies.len > 0) {
                for (home_resp.set_cookies) |sc| try collected_cookies.append(arena, sc);
                cookie_hdr = try guard.mergeSetCookies(arena, cookie_hdr, home_resp.set_cookies);
            }
        } else {
            return .{ .err = .{ .engine = .startpage, .kind = .blocked, .detail = "Startpage Anubis PoW difficulty too high or rejected", .http_status = home_resp.status, .elapsed_ms = home_resp.elapsed_ms } };
        }
    }

    const sc_token = extractScToken(arena, home_resp.body) orelse {
        return .{ .err = .{ .engine = .startpage, .kind = .blocked, .detail = "Startpage missing sc form token (captcha/bot wall)", .http_status = home_resp.status, .elapsed_ms = home_resp.elapsed_ms } };
    };

    // Step 2: POST /sp/search on HTTP/1.1 with form payload + Origin/Referer (do NOT inject synthetic
    // `preferences` cookie, which Startpage WAF rejects with 403 / empty SERP).
    return executePostSearch(arena, req, is_japanese, lang_hdr, cookie_hdr, sc_token, &collected_cookies);
}

fn tryPostSearch(
    arena: std.mem.Allocator,
    req: types.SearchRequest,
    is_japanese: bool,
    lang_hdr: []const u8,
    cookie_hdr: []const u8,
    sc_token: []const u8,
    collected_cookies: *std.ArrayList([]const u8),
) !?types.EngineOutcome {
    const out = try executePostSearch(arena, req, is_japanese, lang_hdr, cookie_hdr, sc_token, collected_cookies);
    return switch (out) {
        .ok => out,
        .err => null,
    };
}

fn executePostSearch(
    arena: std.mem.Allocator,
    req: types.SearchRequest,
    is_japanese: bool,
    lang_hdr: []const u8,
    cookie_hdr: []const u8,
    sc_token: []const u8,
    collected_cookies: *std.ArrayList([]const u8),
) !types.EngineOutcome {
    const encoded_q = try common.urlEncode(arena, req.query);
    const encoded_sc = try common.urlEncode(arena, sc_token);
    const with_date: []const u8 = switch (req.time_range) {
        .any => "",
        .day => "d",
        .week => "w",
        .month => "m",
        .year => "y",
    };
    const lang_name = if (is_japanese) "japanese" else "english";

    const form_body = try std.fmt.allocPrint(
        arena,
        "query={s}&cat=web&t=device&sc={s}&with_date={s}&abd=1&abe=1&qsr=all&qadf=none&language={s}&lui={s}&segment=startpage.udog",
        .{ encoded_q, encoded_sc, with_date, lang_name, lang_name },
    );

    const post_headers = [_][]const u8{
        lang_hdr,
        "Origin: https://www.startpage.com",
        "Referer: https://www.startpage.com/",
        "Content-Type: application/x-www-form-urlencoded",
    };
    const resp = http.get(arena, "https://www.startpage.com/sp/search", .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
        .impersonate = true,
        .http1_only = true,
        .post_body = form_body,
        .headers = &post_headers,
    }) catch |err| return common.mapHttpError(.startpage, err);

    for (resp.set_cookies) |sc| try collected_cookies.append(arena, sc);

    if (resp.status == 429) {
        return .{ .err = .{ .engine = .startpage, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (std.mem.indexOf(u8, resp.final_url, "/sp/captcha") != null or resp.status == 403) {
        return .{ .err = .{ .engine = .startpage, .kind = .blocked, .detail = "Startpage CAPTCHA or 403", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms, .retry_after_sec = resp.retry_after_sec } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .startpage, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const items = try parseSerpHtml(arena, resp.body);
    if (items.len == 0) {
        if (std.mem.indexOf(u8, resp.body, "id=\"anubis_challenge\"") != null or
            std.mem.indexOf(u8, resp.body, "/sp/captcha") != null)
        {
            return .{ .err = .{ .engine = .startpage, .kind = .blocked, .detail = "Startpage challenge wall", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
        }
        return .{ .err = .{ .engine = .startpage, .kind = .parser_broken, .detail = "HTTP 200 but 0 AppSerpWeb web-google items extracted", .http_status = 200, .elapsed_ms = resp.elapsed_ms } };
    }

    const next_sc = extractScToken(arena, resp.body) orelse sc_token;

    return .{ .ok = .{
        .results = items,
        .elapsed_ms = resp.elapsed_ms,
        .set_cookies = try collected_cookies.toOwnedSlice(arena),
        .session_token = next_sc,
    } };
}

fn solveAnubisAndPass(
    arena: std.mem.Allocator,
    html: []const u8,
    cookie_hdr: []const u8,
    req: types.SearchRequest,
    lang_hdr: []const u8,
) !?[][]u8 {
    const marker = "id=\"anubis_challenge\"";
    const mpos = std.mem.indexOf(u8, html, marker) orelse return null;
    const gt = std.mem.indexOfScalarPos(u8, html, mpos, '>') orelse return null;
    const end = std.mem.indexOfPos(u8, html, gt + 1, "</script>") orelse return null;
    const json_str = std.mem.trim(u8, html[gt + 1 .. end], " \t\r\n");

    const parsed = std.json.parseFromSlice(AnubisPayload, arena, json_str, .{ .ignore_unknown_fields = true }) catch return null;
    const diff = parsed.value.rules.difficulty;
    const id = parsed.value.challenge.id;
    const rdata = parsed.value.challenge.randomData;
    if (id.len == 0 or rdata.len == 0 or diff == 0 or diff > 4) return null;

    var nonce: u64 = 0;
    const max_iters: u64 = 500_000;
    var digest: [32]u8 = undefined;
    var num_buf: [32]u8 = undefined;
    var found = false;

    while (nonce < max_iters) : (nonce += 1) {
        const nstr = std.fmt.bufPrint(&num_buf, "{d}", .{nonce}) catch break;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(rdata);
        hasher.update(nstr);
        hasher.final(&digest);
        if (hasLeadingZeroHex(&digest, diff)) {
            found = true;
            break;
        }
    }
    if (!found) return null;

    const hex_digest = std.fmt.bytesToHex(digest, .lower);
    const pass_url = try std.fmt.allocPrint(
        arena,
        "https://www.startpage.com/.within.website/x/cmd/anubis/api/pass-challenge?id={s}&response={s}&nonce={d}&redir=%2F&elapsedTime=1",
        .{ id, hex_digest, nonce },
    );
    const hdrs = [_][]const u8{
        lang_hdr,
        "Referer: https://www.startpage.com/",
    };
    const resp = http.get(arena, pass_url, .{
        .timeout_ms = req.timeout_ms,
        .proxy = req.proxy,
        .cookie_header = if (cookie_hdr.len > 0) cookie_hdr else null,
        .impersonate = true,
        .http1_only = true,
        .follow_redirects = false,
        .headers = &hdrs,
    }) catch return null;

    if (resp.set_cookies.len == 0) return null;
    return resp.set_cookies;
}

fn hasLeadingZeroHex(digest: *const [32]u8, hex_zeros: u32) bool {
    const full_bytes = hex_zeros / 2;
    for (0..full_bytes) |i| {
        if (digest[i] != 0) return false;
    }
    if (hex_zeros % 2 == 1) {
        if ((digest[full_bytes] & 0xF0) != 0) return false;
    }
    return true;
}

fn extractScToken(arena: std.mem.Allocator, html: []const u8) ?[]const u8 {
    if (lexbor.Document.parse(html)) |doc| {
        defer doc.deinit();
        if (lexbor.findSelectors(arena, doc.root(), "input[name=\"sc\"]", 4)) |inputs| {
            for (inputs) |node| {
                const el = node.element() orelse continue;
                if (el.attr("value")) |v| {
                    if (v.len >= 16) return arena.dupe(u8, v) catch null;
                }
            }
        } else |_| {}
    } else |_| {}

    // Fallback for SERP HTML where `sc` is embedded in JSON (`"sc":"..."`).
    const marker = "\"sc\":\"";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, html, pos, marker)) |idx| {
        const start = idx + marker.len;
        const end = std.mem.indexOfScalarPos(u8, html, start, '"') orelse break;
        const val = html[start..end];
        if (val.len >= 20 and val.len <= 256) {
            return arena.dupe(u8, val) catch null;
        }
        pos = end + 1;
    }
    return null;
}

/// Extracts balanced `{...}` JSON object starting at `start_brace`.
fn sliceBalancedJson(src: []const u8, start_brace: usize) ?[]const u8 {
    if (start_brace >= src.len or src[start_brace] != '{') return null;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i = start_brace;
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
        } else if (ch == '{') {
            depth += 1;
        } else if (ch == '}') {
            depth -= 1;
            if (depth == 0) return src[start_brace .. i + 1];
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

pub fn parseSerpHtml(arena: std.mem.Allocator, html: []const u8) ![]types.RawResult {
    var out: std.ArrayList(types.RawResult) = .empty;

    // Strategy 1: Scan all occurrences of `UIStartpage.AppSerpWeb` (earlier occurrences in
    // Startpage's hydration error handler are JS snippets like `fetch('/sp/serr', {...})`).
    // Parse with `std.json.Value` so polymorphic ad/enrichment regions never break decoding.
    var search_pos: usize = 0;
    while (std.mem.indexOfPos(u8, html, search_pos, "UIStartpage.AppSerpWeb")) |pos| {
        search_pos = pos + "UIStartpage.AppSerpWeb".len;
        const brace_start = std.mem.indexOfScalarPos(u8, html, search_pos, '{') orelse continue;
        // Real React.createElement(UIStartpage.AppSerpWeb, {...}) has `{` immediately after `, `.
        if (brace_start - search_pos > 16) continue;
        const json_slice = sliceBalancedJson(html, brace_start) orelse continue;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, json_slice, .{}) catch continue;
        if (parsed.value != .object) continue;
        const render_v = parsed.value.object.get("render") orelse continue;
        if (render_v != .object) continue;
        const presenter_v = render_v.object.get("presenter") orelse continue;
        if (presenter_v != .object) continue;
        const regions_v = presenter_v.object.get("regions") orelse continue;
        if (regions_v != .object) continue;
        const mainline_v = regions_v.object.get("mainline") orelse continue;
        if (mainline_v != .array) continue;

        for (mainline_v.array.items) |reg_v| {
            if (reg_v != .object) continue;
            const dt = jsonStr(reg_v.object, "display_type") orelse continue;
            if (!std.mem.eql(u8, dt, "web-google") and !std.mem.eql(u8, dt, "web-bing")) continue;
            const res_v = reg_v.object.get("results") orelse continue;
            if (res_v != .array) continue;

            for (res_v.array.items) |it_v| {
                if (it_v != .object) continue;
                const url = jsonStr(it_v.object, "clickUrl") orelse jsonStr(it_v.object, "url") orelse continue;
                const title_raw = jsonStr(it_v.object, "title") orelse continue;

                const title_stripped = try common.stripHtmlTags(arena, title_raw);
                const title_dec = try common.decodeHtmlEntities(arena, title_stripped);
                const title = try common.collapseWhitespace(arena, title_dec);
                if (title.len == 0) continue;

                const desc = if (jsonStr(it_v.object, "description")) |d| blk: {
                    const d_stripped = try common.stripHtmlTags(arena, d);
                    const d_dec = try common.decodeHtmlEntities(arena, d_stripped);
                    break :blk try common.collapseWhitespace(arena, d_dec);
                } else "";

                try out.append(arena, .{
                    .url = try arena.dupe(u8, url),
                    .title = title,
                    .content = desc,
                    .engine = .startpage,
                    .position = out.items.len + 1,
                });
            }
        }
        if (out.items.len > 0) break;
    }
    if (out.items.len > 0) return out.toOwnedSlice(arena);

    // Strategy 2: SSR HTML DOM fallback (`div.result` / `div.w-gl__result`).
    const doc = lexbor.Document.parse(html) catch return &.{};
    defer doc.deinit();

    const cards = lexbor.findSelectors(arena, doc.root(), "div.w-gl__result, div.result", 30) catch return &.{};
    for (cards) |card| {
        const links = lexbor.findSelectors(arena, card, "a.result-title[href], a.w-gl__result-title[href], a.result-link[href]", 1) catch &.{};
        if (links.len == 0) continue;
        const el = links[0].element() orelse continue;
        const href = el.attr("href") orelse continue;
        if (!std.mem.startsWith(u8, href, "http://") and !std.mem.startsWith(u8, href, "https://")) continue;

        const title = try common.nodeText(arena, links[0]);
        if (title.len == 0) continue;

        const snips = lexbor.findSelectors(arena, card, "p.description, p.w-gl__description", 1) catch &.{};
        const desc = if (snips.len > 0) try common.nodeText(arena, snips[0]) else "";

        try out.append(arena, .{
            .url = try arena.dupe(u8, href),
            .title = title,
            .content = desc,
            .engine = .startpage,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "parses Startpage embedded AppSerpWeb web-google JSON" {
    const sample =
        \\<html><body><script>
        \\React.createElement(UIStartpage.AppSerpWeb, {"render":{"presenter":{"regions":{"mainline":[
        \\  {"display_type":"web-google","results":[
        \\    {"title":"Zig &amp; Systems","clickUrl":"https://ziglang.org/","description":"Fast language."}
        \\  ]}
        \\]}}}}, null);
        \\</script></body></html>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const items = try parseSerpHtml(arena.allocator(), sample);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", items[0].url);
    try std.testing.expectEqualStrings("Zig & Systems", items[0].title);
    try std.testing.expectEqualStrings("Fast language.", items[0].content);
}
