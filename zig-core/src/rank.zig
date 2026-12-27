//! Pure-function post-processing pipeline:
//! 1. Redirect unwrapping & URL normalization (utm_*, fbclid, gclid, trailing slash)
//! 2. Domain include/exclude filtering
//! 3. Weighted Reciprocal Rank Fusion (RRF, k = 60) with deduplication
//! 4. Per-domain diversity cap and primary-source / noise adjustments

const std = @import("std");
const types = @import("types.zig");
const router = @import("router.zig");
const text = @import("text.zig");

const rrf_k: f64 = 60.0;

pub fn percentDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            if (hexVal(input[i + 1])) |hi| {
                if (hexVal(input[i + 2])) |lo| {
                    try out.append(allocator, (hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Unwraps known search-engine redirect wrappers (DDG `uddg=`, Yahoo `/RU=.../RK=`, Google `/url?q=`).
pub fn unwrapRedirect(allocator: std.mem.Allocator, raw_url: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");

    // DuckDuckGo: //duckduckgo.com/l/?uddg=...&rut=... or /l/?uddg=...
    if (std.mem.indexOf(u8, trimmed, "uddg=")) |idx| {
        const rest = trimmed[idx + "uddg=".len ..];
        const end = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
        return percentDecode(allocator, rest[0..end]);
    }

    // Yahoo redirect: .../RU=<encoded>/RK=...
    if (std.mem.indexOf(u8, trimmed, "/RU=")) |idx| {
        const rest = trimmed[idx + "/RU=".len ..];
        const end = std.mem.indexOf(u8, rest, "/R") orelse rest.len;
        return percentDecode(allocator, rest[0..end]);
    }

    // Google redirect: /url?q=<encoded>&...
    if (std.mem.startsWith(u8, trimmed, "/url?q=")) {
        const rest = trimmed["/url?q=".len..];
        const end = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
        return percentDecode(allocator, rest[0..end]);
    }

    // Bing click-tracking redirect: https://www.bing.com/ck/a?...&u=a1<base64url>
    if (std.mem.indexOf(u8, trimmed, "bing.com/ck/a") != null) {
        if (std.mem.indexOf(u8, trimmed, "&u=a1")) |idx| {
            const rest = trimmed[idx + "&u=a1".len ..];
            const end = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
            const b64 = rest[0..end];
            const dec = std.base64.url_safe_no_pad.Decoder;
            if (dec.calcSizeForSlice(b64)) |dec_len| {
                const buf = try allocator.alloc(u8, dec_len);
                if (dec.decode(buf, b64)) |_| {
                    if (std.mem.startsWith(u8, buf, "http://") or std.mem.startsWith(u8, buf, "https://")) {
                        return buf;
                    }
                } else |_| {}
                allocator.free(buf);
            } else |_| {}
        }
    }

    if (std.mem.startsWith(u8, trimmed, "//")) {
        return std.fmt.allocPrint(allocator, "https:{s}", .{trimmed});
    }

    return allocator.dupe(u8, trimmed);
}

/// Strips tracking query parameters (`utm_*`, `fbclid`, `gclid`, `yclid`) and fragments.
pub fn cleanUrl(allocator: std.mem.Allocator, raw_url: []const u8) ![]u8 {
    const unwrapped = try unwrapRedirect(allocator, raw_url);
    defer allocator.free(unwrapped);
    if (arxivId(unwrapped)) |id| return std.fmt.allocPrint(allocator, "https://arxiv.org/abs/{s}", .{id});

    const no_frag = if (std.mem.indexOfScalar(u8, unwrapped, '#')) |h| unwrapped[0..h] else unwrapped;
    const q_pos = std.mem.indexOfScalar(u8, no_frag, '?') orelse {
        return allocator.dupe(u8, no_frag);
    };

    const base = no_frag[0..q_pos];
    const qs = no_frag[q_pos + 1 ..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);

    var first = true;
    var it = std.mem.splitScalar(u8, qs, '&');
    while (it.next()) |param| {
        if (param.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse param.len;
        const key = param[0..eq];
        if (isTrackingParam(key)) continue;
        try out.append(allocator, if (first) '?' else '&');
        try out.appendSlice(allocator, param);
        first = false;
    }
    return out.toOwnedSlice(allocator);
}

/// The id of the paper behind an address on arxiv.org, without the version. Also its DOI and its PDF.
fn arxivId(url: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{ "arxiv.org/abs/", "arxiv.org/pdf/", "arxiv.org/html/", "doi.org/10.48550/arxiv." };
    var rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else return null;
    if (std.ascii.startsWithIgnoreCase(rest, "www.")) rest = rest[4..];
    for (prefixes) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(rest, prefix)) continue;
        const tail = rest[prefix.len..];
        var end: usize = 0;
        while (end < tail.len and (std.ascii.isDigit(tail[end]) or tail[end] == '.')) end += 1;
        const id = std.mem.trimEnd(u8, tail[0..end], ".");
        // Old ids like `hep-th/9901001` stay as they are.
        return if (id.len >= 9 and id[4] == '.') id else null;
    }
    return null;
}

fn isTrackingParam(key: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(key, "utm_")) return true;
    const list = [_][]const u8{ "fbclid", "gclid", "yclid", "mc_cid", "mc_eid", "ref_src", "spm" };
    for (list) |k| {
        if (std.ascii.eqlIgnoreCase(key, k)) return true;
    }
    return false;
}

/// Extracts lowercase host (without port) from an HTTP(S) URL.
pub fn extractDomain(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |idx| {
        rest = rest[idx + 3 ..];
    }
    if (std.mem.indexOfScalar(u8, rest, '/')) |idx| {
        rest = rest[0..idx];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |idx| {
        rest = rest[0..idx];
    }
    if (std.mem.indexOfScalar(u8, rest, ':')) |idx| {
        rest = rest[0..idx];
    }
    if (std.ascii.startsWithIgnoreCase(rest, "www.")) rest = rest[4..];
    return rest;
}

/// Canonical deduplication key: lowercase host (without leading `www.`/`m.`), path without trailing slash, plus cleaned query.
pub fn dedupKey(allocator: std.mem.Allocator, cleaned_url: []const u8) ![]u8 {
    var rest = cleaned_url;
    if (std.mem.indexOf(u8, rest, "://")) |idx| {
        rest = rest[idx + 3 ..];
    }
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    var host = if (slash) |s| rest[0..s] else rest;
    const path_and_q = if (slash) |s| rest[s..] else "";

    if (std.ascii.startsWithIgnoreCase(host, "www.")) host = host[4..];
    if (std.ascii.startsWithIgnoreCase(host, "m.")) host = host[2..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (host) |c| try out.append(allocator, std.ascii.toLower(c));

    if (std.mem.indexOfScalar(u8, path_and_q, '?')) |q| {
        var path = path_and_q[0..q];
        while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
        try out.appendSlice(allocator, path);
        try out.appendSlice(allocator, path_and_q[q..]);
    } else {
        var path = path_and_q;
        while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
        if (path.len == 1 and path[0] == '/') {
            // Normalize root slash away so https://example.com and https://example.com/ merge.
        } else {
            try out.appendSlice(allocator, path);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn domainMatches(host: []const u8, filter: []const u8) bool {
    if (host.len == 0 or filter.len == 0) return false;
    var f = filter;
    if (std.ascii.startsWithIgnoreCase(f, "www.")) f = f[4..];
    var h = host;
    if (std.ascii.startsWithIgnoreCase(h, "www.")) h = h[4..];

    if (std.ascii.eqlIgnoreCase(h, f)) return true;
    if (h.len > f.len and h[h.len - f.len - 1] == '.') {
        return std.ascii.eqlIgnoreCase(h[h.len - f.len ..], f);
    }
    return false;
}

fn domainQualityMultiplier(domain: []const u8) f64 {
    // Penalize Japanese Q&A forums and known scraper/content-farm domains.
    if (domainMatches(domain, "chiebukuro.yahoo.co.jp") or
        domainMatches(domain, "r-jc.jp") or
        domainMatches(domain, "oshiete.goo.ne.jp") or
        domainMatches(domain, "okwave.jp"))
    {
        return 0.55;
    }
    if (std.ascii.endsWithIgnoreCase(domain, ".go.jp") or
        std.ascii.endsWithIgnoreCase(domain, ".lg.jp") or
        std.ascii.endsWithIgnoreCase(domain, ".gov") or
        std.ascii.endsWithIgnoreCase(domain, ".edu") or
        std.ascii.endsWithIgnoreCase(domain, ".ac.jp"))
    {
        return 1.15;
    }
    if (domainMatches(domain, "docs.rs") or
        domainMatches(domain, "github.com") or
        domainMatches(domain, "ziglang.org") or
        domainMatches(domain, "rust-lang.org") or
        domainMatches(domain, "python.org") or
        domainMatches(domain, "go.dev") or
        domainMatches(domain, "cppreference.com") or
        domainMatches(domain, "sqlite.org") or
        domainMatches(domain, "postgresql.org") or
        domainMatches(domain, "postgresql.jp") or
        domainMatches(domain, "typescriptlang.org") or
        domainMatches(domain, "nginx.org") or
        domainMatches(domain, "git-scm.com") or
        domainMatches(domain, "kernel.org") or
        domainMatches(domain, "kubernetes.io") or
        domainMatches(domain, "docker.com") or
        domainMatches(domain, "rfc-editor.org") or
        domainMatches(domain, "w3.org") or
        domainMatches(domain, "duckdb.org") or
        domainMatches(domain, "curl.se") or
        domainMatches(domain, "freedesktop.org") or
        domainMatches(domain, "man7.org") or
        domainMatches(domain, "modelcontextprotocol.io") or
        domainMatches(domain, "arxiv.org") or
        domainMatches(domain, "europepmc.org") or
        domainMatches(domain, "dblp.org") or
        domainMatches(domain, "doi.org") or
        domainMatches(domain, "stackoverflow.com") or
        domainMatches(domain, "zenn.dev") or
        domainMatches(domain, "wikipedia.org") or
        domainMatches(domain, "developer.mozilla.org"))
    {
        return 1.12;
    }
    return 1.0;
}

fn effectiveDomainCap(category: types.QueryCategory, domain: []const u8, base_cap: usize) usize {
    if (category == .academic) {
        if (domainMatches(domain, "arxiv.org") or
            domainMatches(domain, "doi.org") or
            domainMatches(domain, "europepmc.org") or
            domainMatches(domain, "dblp.org") or
            domainMatches(domain, "pubmed.ncbi.nlm.nih.gov"))
        {
            return @max(base_cap, 4);
        }
    }
    return base_cap;
}

/// Rejects non-HTTP(S) schemes, userinfo tricks, localhost, `.local`/`.internal`,
/// and private/loopback/link-local/metadata IP literals in returned search results.
pub fn isSafeResultUrl(url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;

    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return false;

    var host = authority;
    if (host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host = host[1..close];
        if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "::")) return false;
        if (std.ascii.startsWithIgnoreCase(host, "fc") or
            std.ascii.startsWithIgnoreCase(host, "fd") or
            std.ascii.startsWithIgnoreCase(host, "fe8") or
            std.ascii.startsWithIgnoreCase(host, "fe9") or
            std.ascii.startsWithIgnoreCase(host, "fea") or
            std.ascii.startsWithIgnoreCase(host, "feb")) return false;
        return host.len > 0;
    }
    if (std.mem.indexOfScalar(u8, host, ':')) |colon| host = host[0..colon];
    if (host.len == 0) return false;

    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.endsWithIgnoreCase(host, ".localhost") or
        std.ascii.endsWithIgnoreCase(host, ".local") or
        std.ascii.endsWithIgnoreCase(host, ".internal")) return false;

    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var is_ipv4 = true;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |part| {
        if (count >= 4 or part.len == 0) {
            is_ipv4 = false;
            break;
        }
        octets[count] = std.fmt.parseInt(u8, part, 10) catch {
            is_ipv4 = false;
            break;
        };
        count += 1;
    }
    if (is_ipv4 and count == 4) {
        const a = octets[0];
        const b = octets[1];
        if (a == 0 or a == 10 or a == 127) return false;
        if (a == 169 and b == 254) return false;
        if (a == 172 and b >= 16 and b <= 31) return false;
        if (a == 192 and b == 168) return false;
        if (a == 100 and b >= 64 and b <= 127) return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isAsciiOnly(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

/// Lexical relevance multiplier (0.15 .. 1.40):
/// - Strongly penalizes completely off-topic results (0 matching query terms -> 0.15x)
///   so noisy HN/arXiv/Bing hits cannot hijack Rank 1 over matching official docs.
/// - Rewards title, URL, and snippet query-term coverage up to 1.40x.
/// - For mixed Japanese+ASCII technical queries, evaluates English/ASCII results against
///   the ASCII terms so official English docs aren't penalized for lacking Japanese words.
fn queryOverlapMultiplier(query: []const u8, title: []const u8, content: []const u8, url: []const u8) f64 {
    if (query.len == 0) return 1.0;
    const cross_lang = router.containsJapanese(query) and !router.containsJapanese(title);

    var terms: usize = 0;
    var title_hits: usize = 0;
    var body_hits: usize = 0;
    var ascii_terms: usize = 0;
    var ascii_title_hits: usize = 0;
    var ascii_body_hits: usize = 0;

    var it = std.mem.tokenizeAny(u8, query, " \t\r\n,.;:/()[]\"'　");
    while (it.next()) |tok| {
        if (tok.len < 2) continue;
        if (std.mem.startsWith(u8, tok, "site:")) continue;
        terms += 1;
        const tok_ascii = isAsciiOnly(tok);
        if (tok_ascii) ascii_terms += 1;

        if (containsIgnoreCase(title, tok)) {
            title_hits += 1;
            if (tok_ascii) ascii_title_hits += 1;
        } else if (containsIgnoreCase(content, tok) or containsIgnoreCase(url, tok)) {
            body_hits += 1;
            if (tok_ascii) ascii_body_hits += 1;
        }
        if (terms >= 8) break;
    }
    if (terms == 0) return 1.0;

    const eff_terms = if (cross_lang and ascii_terms >= 1) ascii_terms else terms;
    const eff_t_hits = if (cross_lang and ascii_terms >= 1) ascii_title_hits else title_hits;
    const eff_b_hits = if (cross_lang and ascii_terms >= 1) ascii_body_hits else body_hits;
    const total_hits = eff_t_hits + eff_b_hits;
    if (total_hits == 0) return 0.15;

    const hit_ratio = @as(f64, @floatFromInt(total_hits)) / @as(f64, @floatFromInt(eff_terms));
    if (hit_ratio < 0.34) return 0.60;

    const t_ratio = @as(f64, @floatFromInt(eff_t_hits)) / @as(f64, @floatFromInt(eff_terms));
    const b_ratio = @as(f64, @floatFromInt(eff_b_hits)) / @as(f64, @floatFromInt(eff_terms));
    return 1.0 + (0.28 * t_ratio) + (0.12 * b_ratio);
}

/// One page, with everything the engines said about it.
const Page = struct {
    url: []const u8,
    /// `url` is a redirect of the engine, because the page itself is not known.
    relayed: bool,
    domain: []const u8,
    title: []const u8,
    content: []const u8,
    published_date: ?[]const u8,
    engines: std.ArrayList(types.EngineId) = .empty,
    positions: std.ArrayList(usize) = .empty,
    score: f64 = 0.0,

    fn betterThan(_: void, a: Page, b: Page) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.positions.items[0] < b.positions.items[0];
    }
};

pub const RankOutput = struct {
    items: []types.RankedResult,
    arena_owner: std.heap.ArenaAllocator,

    pub fn deinit(self: *RankOutput) void {
        self.arena_owner.deinit();
    }
};

fn wantsDomain(req: types.SearchRequest, domain: []const u8) bool {
    for (req.exclude_domains) |excluded| {
        if (domainMatches(domain, excluded)) return false;
    }
    if (req.include_domains.len == 0) return true;
    for (req.include_domains) |included| {
        if (domainMatches(domain, included)) return true;
    }
    return false;
}

/// Search pages cut long titles and add the site name, so one title may be the start of the other.
fn sameTitle(a: []const u8, b: []const u8) bool {
    const x = std.mem.trimEnd(u8, a, " .…");
    const y = std.mem.trimEnd(u8, b, " .…");
    const n = @min(x.len, y.len);
    return n >= 12 and std.ascii.eqlIgnoreCase(x[0..n], y[0..n]);
}

/// Merges the results of all engines into pages, most relevant first.
fn fuse(arena: std.mem.Allocator, raw_items: []const types.RawResult, req: types.SearchRequest, category: types.QueryCategory) ![]Page {
    var pages: std.ArrayList(Page) = .empty;
    var by_key: std.StringHashMapUnmanaged(usize) = .empty;

    // Results that hide their page come last, so that they can join a page that is already known.
    for ([_]bool{ false, true }) |relayed| for (raw_items) |item| {
        if (relayed != (item.host.len > 0)) continue;
        const url = try cleanUrl(arena, item.url);
        if (!isSafeResultUrl(url)) continue;
        const domain = try std.ascii.allocLowerString(arena, extractDomain(if (relayed) item.host else url));
        if (domain.len == 0 or !wantsDomain(req, domain)) continue;

        const known: ?usize = if (relayed) for (pages.items, 0..) |page, i| {
            if (std.mem.eql(u8, page.domain, domain) and sameTitle(page.title, item.title)) break i;
        } else null else null;
        const slot = try by_key.getOrPut(arena, try dedupKey(arena, url));
        const index = known orelse if (slot.found_existing) slot.value_ptr.* else blk: {
            try pages.append(arena, .{
                .url = url,
                .relayed = relayed,
                .domain = domain,
                .title = item.title,
                .content = item.content,
                .published_date = item.published_date,
            });
            break :blk pages.items.len - 1;
        };
        slot.value_ptr.* = index;

        const page = &pages.items[index];
        if (item.content.len > page.content.len) page.content = item.content;
        if (page.published_date == null) page.published_date = item.published_date;
        if (std.mem.indexOfScalar(types.EngineId, page.engines.items, item.engine) != null) continue;
        try page.engines.append(arena, item.engine);
        try page.positions.append(arena, item.position);
        const position: f64 = @floatFromInt(@max(item.position, 1));
        page.score += router.weight(category, item.engine) / (rrf_k + position);
    };

    for (pages.items) |*page| {
        page.score *= domainQualityMultiplier(page.domain) * queryOverlapMultiplier(req.query, page.title, page.content, page.url);
    }
    std.mem.sort(Page, pages.items, {}, Page.betterThan);
    return pages.items;
}

pub fn rankResults(
    backing_allocator: std.mem.Allocator,
    raw_items: []const types.RawResult,
    req: types.SearchRequest,
    category: types.QueryCategory,
) !RankOutput {
    var arena_owner = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena_owner.deinit();
    const arena = arena_owner.allocator();
    var scratch_owner = std.heap.ArenaAllocator.init(backing_allocator);
    defer scratch_owner.deinit();
    const scratch = scratch_owner.allocator();

    const enforce_cap = req.max_per_domain > 0 and req.include_domains.len == 0;
    var domain_counts: std.StringHashMapUnmanaged(usize) = .empty;
    var final_list: std.ArrayList(types.RankedResult) = .empty;
    var remaining_chars: usize = req.max_chars;

    for (try fuse(scratch, raw_items, req, category)) |page| {
        if (final_list.items.len >= req.max_results) break;
        const count = try domain_counts.getOrPutValue(scratch, page.domain, 0);
        if (enforce_cap and count.value_ptr.* >= effectiveDomainCap(category, page.domain, req.max_per_domain)) continue;
        count.value_ptr.* += 1;

        var content = page.content;
        if (req.max_chars > 0) {
            const per_item_cap = @max(req.max_chars / @max(req.max_results, 1), 160);
            content = text.truncateUtf8(content, @min(remaining_chars, per_item_cap));
            remaining_chars -= content.len;
        }
        try final_list.append(arena, .{
            .rank = final_list.items.len + 1,
            .url = try arena.dupe(u8, page.url),
            .title = try arena.dupe(u8, page.title),
            .content = try arena.dupe(u8, content),
            .engine = page.engines.items[0],
            .engines = try arena.dupe(types.EngineId, page.engines.items),
            .positions = try arena.dupe(usize, page.positions.items),
            .score = page.score,
            .category = page.engines.items[0].category(),
            .domain = try arena.dupe(u8, page.domain),
            .published_date = if (page.published_date) |p| try arena.dupe(u8, p) else null,
        });
    }

    return .{ .items = try final_list.toOwnedSlice(arena), .arena_owner = arena_owner };
}

test "a result that hides its page joins the known page of the same site and title" {
    const t = std.testing;
    const relay = "https://search.brave.com/go/v1/";
    const raw = [_]types.RawResult{
        .{ .url = relay ++ "a", .host = "www.postgresql.org", .title = "PostgreSQL: Documentation: 19: VACUUM", .content = "a long snippet of the page", .engine = .brave, .position = 1 },
        .{ .url = relay ++ "b", .host = "www.postgresql.org", .title = "PostgreSQL: Documentation: 19: 24.1. Routine Vacuuming", .content = "", .engine = .brave, .position = 2 },
        .{ .url = "https://www.postgresql.org/docs/current/sql-vacuum.html", .title = "PostgreSQL: Documentation: 19: VA...", .content = "", .engine = .yahoo_jp, .position = 1 },
    };
    var out = try rankResults(t.allocator, &raw, .{ .query = "postgresql vacuum" }, .tech);
    defer out.deinit();
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqualStrings("https://www.postgresql.org/docs/current/sql-vacuum.html", out.items[0].url);
    try t.expectEqual(@as(usize, 2), out.items[0].engines.len);
    try t.expectEqualStrings("a long snippet of the page", out.items[0].content);
    try t.expectEqualStrings("postgresql.org", out.items[1].domain);
}

test "one arXiv paper is one page, whatever its address" {
    const t = std.testing;
    const raw = [_]types.RawResult{
        .{ .url = "http://arxiv.org/abs/1706.03762v7", .title = "Attention Is All You Need", .content = "", .engine = .arxiv, .position = 1 },
        .{ .url = "https://doi.org/10.48550/arXiv.1706.03762", .title = "Attention Is All You Need", .content = "", .engine = .openalex, .position = 1 },
        .{ .url = "https://arxiv.org/pdf/1706.03762.pdf", .title = "Attention Is All You Need", .content = "", .engine = .yahoo_jp, .position = 1 },
        .{ .url = "https://arxiv.org/list/cs.CL/recent", .title = "attention", .content = "", .engine = .yahoo_jp, .position = 2 },
    };
    var out = try rankResults(t.allocator, &raw, .{ .query = "attention" }, .academic);
    defer out.deinit();
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqualStrings("https://arxiv.org/abs/1706.03762", out.items[0].url);
    try t.expectEqual(@as(usize, 3), out.items[0].engines.len);
}

test "unwraps ddg, yahoo, google redirects and strips utm params" {
    const t = std.testing;
    const alloc = t.allocator;

    const url1 = try cleanUrl(alloc, "//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fpost%3Futm_source%3Dddg%26id%3D42&rut=abc");
    defer alloc.free(url1);
    try t.expectEqualStrings("https://example.com/post?id=42", url1);

    const url2 = try cleanUrl(alloc, "https://r.search.yahoo.com/_ylt=abc/RU=https%3A%2F%2Fwww.nta.go.jp%2Ftaxes%2F1120.htm/RK=2/RS=xyz");
    defer alloc.free(url2);
    try t.expectEqualStrings("https://www.nta.go.jp/taxes/1120.htm", url2);

    const url3 = try cleanUrl(alloc, "/url?q=https%3A%2F%2Fziglang.org%2F&sa=U&ved=123");
    defer alloc.free(url3);
    try t.expectEqualStrings("https://ziglang.org/", url3);
}

test "weighted RRF merges duplicates and enforces domain cap" {
    const t = std.testing;
    const raw = [_]types.RawResult{
        .{ .url = "https://www.example.com/a?utm_source=x", .title = "A", .content = "short", .engine = .yahoo_jp, .position = 1 },
        .{ .url = "https://example.com/a/", .title = "A", .content = "much longer snippet", .engine = .brave, .position = 2 },
        .{ .url = "https://example.com/b", .title = "B", .content = "b", .engine = .yahoo_jp, .position = 2 },
        .{ .url = "https://example.com/c", .title = "C", .content = "c", .engine = .yahoo_jp, .position = 3 },
        .{ .url = "https://other.jp/d", .title = "D", .content = "d", .engine = .brave, .position = 3 },
    };

    var out = try rankResults(t.allocator, &raw, .{ .query = "テスト", .max_results = 5, .max_per_domain = 2 }, .ja_general);
    defer out.deinit();

    // /a merged across 2 engines -> rank 1; /b -> rank 2; /c capped (3rd on example.com); /d -> rank 3
    try t.expectEqual(@as(usize, 3), out.items.len);
    try t.expectEqual(@as(usize, 2), out.items[0].engines.len);
    try t.expectEqualStrings("much longer snippet", out.items[0].content);
    try t.expectEqualStrings("other.jp", out.items[2].domain);
}

test "blocks unsafe schemes and SSRF private/metadata URLs and enforces max_chars" {
    const t = std.testing;
    const raw = [_]types.RawResult{
        .{ .url = "javascript:alert(1)", .title = "XSS", .content = "bad", .engine = .brave, .position = 1 },
        .{ .url = "http://169.254.169.254/latest/meta-data/", .title = "AWS", .content = "meta", .engine = .brave, .position = 2 },
        .{ .url = "http://127.0.0.1:8080/admin", .title = "Local", .content = "loc", .engine = .brave, .position = 3 },
        .{ .url = "http://localhost/secret", .title = "Local2", .content = "loc2", .engine = .brave, .position = 4 },
        .{ .url = "https://ziglang.org/documentation/master/", .title = "Zig Documentation", .content = "This is a very long snippet about the Zig programming language standard library and comptime evaluation features.", .engine = .brave, .position = 5 },
    };

    var out = try rankResults(t.allocator, &raw, .{ .query = "zig documentation", .max_results = 5, .max_chars = 40 }, .tech);
    defer out.deinit();

    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectEqualStrings("https://ziglang.org/documentation/master/", out.items[0].url);
    try t.expect(out.items[0].content.len <= 40);
}

test "academic category relaxes domain cap to 4 for arxiv/doi/europepmc/dblp" {
    const t = std.testing;
    const raw = [_]types.RawResult{
        .{ .url = "https://arxiv.org/abs/1706.03762", .title = "Attention Is All You Need", .content = "transformer paper", .engine = .arxiv, .position = 1 },
        .{ .url = "https://arxiv.org/abs/2005.14165", .title = "Language Models are Few-Shot Learners", .content = "transformer paper", .engine = .arxiv, .position = 2 },
        .{ .url = "https://arxiv.org/abs/2302.13971", .title = "LLaMA Transformer Paper", .content = "transformer paper", .engine = .arxiv, .position = 3 },
        .{ .url = "https://arxiv.org/abs/2307.09288", .title = "Llama 2 Transformer Paper", .content = "transformer paper", .engine = .arxiv, .position = 4 },
        .{ .url = "https://arxiv.org/abs/2401.00001", .title = "Fifth Transformer Paper", .content = "transformer paper", .engine = .arxiv, .position = 5 },
    };

    var out = try rankResults(t.allocator, &raw, .{ .query = "transformer paper", .max_results = 10, .max_per_domain = 2 }, .academic);
    defer out.deinit();

    // Academic repositories allow up to 4 results per domain instead of 2.
    try t.expectEqual(@as(usize, 4), out.items.len);
}
