//! Core data types shared across ZigXNG modules.
//! Informed by SearXNG / RustXNG JSON schemas with typed failures (zero fake-success).

const std = @import("std");

/// The same number as in build.zig.zon.
pub const version = "0.1.0";

pub const EngineId = enum {
    google,
    startpage,
    google_news,
    yahoo_jp,
    bing,
    brave,
    mwmbl,
    mdn,
    doc_catalog,
    mojeek,
    marginalia,
    ddg,
    hackernews,
    stackexchange,
    arxiv,
    openalex,
    europepmc,
    dblp,
    egov_laws,
    wikipedia,
    github,
    zenn,
    qiita,

    pub fn name(self: EngineId) []const u8 {
        return switch (self) {
            .google => "google",
            .startpage => "startpage",
            .google_news => "google_news",
            .yahoo_jp => "yahoo_jp",
            .bing => "bing",
            .brave => "brave",
            .mwmbl => "mwmbl",
            .mdn => "mdn",
            .doc_catalog => "doc_catalog",
            .mojeek => "mojeek",
            .marginalia => "marginalia",
            .ddg => "ddg",
            .hackernews => "hackernews",
            .stackexchange => "stackexchange",
            .arxiv => "arxiv",
            .openalex => "openalex",
            .europepmc => "europepmc",
            .dblp => "dblp",
            .egov_laws => "egov_laws",
            .wikipedia => "wikipedia",
            .github => "github",
            .zenn => "zenn",
            .qiita => "qiita",
        };
    }

    pub fn fromName(s: []const u8) ?EngineId {
        if (std.ascii.eqlIgnoreCase(s, "google") or std.ascii.eqlIgnoreCase(s, "g")) return .google;
        if (std.ascii.eqlIgnoreCase(s, "startpage") or std.ascii.eqlIgnoreCase(s, "sp")) return .startpage;
        if (std.ascii.eqlIgnoreCase(s, "google_news") or std.ascii.eqlIgnoreCase(s, "gnews") or std.ascii.eqlIgnoreCase(s, "news")) return .google_news;
        if (std.ascii.eqlIgnoreCase(s, "yahoo_jp") or std.ascii.eqlIgnoreCase(s, "yahoo")) return .yahoo_jp;
        if (std.ascii.eqlIgnoreCase(s, "bing")) return .bing;
        if (std.ascii.eqlIgnoreCase(s, "brave")) return .brave;
        if (std.ascii.eqlIgnoreCase(s, "mwmbl")) return .mwmbl;
        if (std.ascii.eqlIgnoreCase(s, "mdn")) return .mdn;
        if (std.ascii.eqlIgnoreCase(s, "doc_catalog") or std.ascii.eqlIgnoreCase(s, "docs")) return .doc_catalog;
        if (std.ascii.eqlIgnoreCase(s, "mojeek")) return .mojeek;
        if (std.ascii.eqlIgnoreCase(s, "marginalia")) return .marginalia;
        if (std.ascii.eqlIgnoreCase(s, "ddg") or std.ascii.eqlIgnoreCase(s, "duckduckgo")) return .ddg;
        if (std.ascii.eqlIgnoreCase(s, "hackernews") or std.ascii.eqlIgnoreCase(s, "hn")) return .hackernews;
        if (std.ascii.eqlIgnoreCase(s, "stackexchange") or std.ascii.eqlIgnoreCase(s, "stackoverflow") or std.ascii.eqlIgnoreCase(s, "so")) return .stackexchange;
        if (std.ascii.eqlIgnoreCase(s, "arxiv")) return .arxiv;
        if (std.ascii.eqlIgnoreCase(s, "openalex")) return .openalex;
        if (std.ascii.eqlIgnoreCase(s, "europepmc") or std.ascii.eqlIgnoreCase(s, "epmc")) return .europepmc;
        if (std.ascii.eqlIgnoreCase(s, "dblp")) return .dblp;
        if (std.ascii.eqlIgnoreCase(s, "egov_laws") or std.ascii.eqlIgnoreCase(s, "egov")) return .egov_laws;
        if (std.ascii.eqlIgnoreCase(s, "wikipedia") or std.ascii.eqlIgnoreCase(s, "wiki")) return .wikipedia;
        if (std.ascii.eqlIgnoreCase(s, "github") or std.ascii.eqlIgnoreCase(s, "gh")) return .github;
        if (std.ascii.eqlIgnoreCase(s, "zenn")) return .zenn;
        if (std.ascii.eqlIgnoreCase(s, "qiita")) return .qiita;
        return null;
    }

    /// Whether the engine understands `site:`. The others are only filtered after they answer.
    pub fn takesSiteOperator(self: EngineId) bool {
        return switch (self) {
            .google, .startpage, .google_news, .yahoo_jp, .brave, .ddg, .bing => true,
            else => false,
        };
    }

    /// How `--freshness` is honoured. An engine that would ignore it is never asked.
    pub fn freshness(self: EngineId) enum { native, by_date, unsupported } {
        return switch (self) {
            // The engine filters by itself.
            .google, .startpage, .google_news, .yahoo_jp, .brave, .ddg => .native,
            // Every result carries its publication date, so old ones are dropped here.
            .hackernews, .arxiv, .openalex, .europepmc, .zenn, .qiita => .by_date,
            .bing, .mwmbl, .mdn, .doc_catalog, .mojeek, .marginalia, .stackexchange, .dblp, .egov_laws, .wikipedia, .github => .unsupported,
        };
    }

    pub fn searchesWeb(self: EngineId) bool {
        return std.mem.eql(u8, self.category(), "general");
    }

    /// Whether the engine is asked for a page meant for browsers, not for a public API.
    pub fn servesBrowsers(self: EngineId) bool {
        return switch (self) {
            .google, .startpage, .yahoo_jp, .bing, .brave, .mojeek, .ddg, .google_news => true,
            else => false,
        };
    }

    pub fn category(self: EngineId) []const u8 {
        return switch (self) {
            .google, .startpage, .yahoo_jp, .bing, .brave, .mwmbl, .mojeek, .marginalia, .ddg => "general",
            .google_news => "news",
            .hackernews, .stackexchange, .github, .mdn, .doc_catalog, .zenn, .qiita => "it",
            .arxiv, .openalex, .europepmc, .dblp => "science",
            .egov_laws => "law",
            .wikipedia => "encyclopedia",
        };
    }
};

pub const all_engines = [_]EngineId{
    .yahoo_jp,
    .bing,
    .brave,
    .mwmbl,
    .mdn,
    .doc_catalog,
    .startpage,
    .google_news,
    .mojeek,
    .marginalia,
    .hackernews,
    .stackexchange,
    .arxiv,
    .openalex,
    .europepmc,
    .dblp,
    .egov_laws,
    .wikipedia,
    .github,
    .zenn,
    .qiita,
    .google,
    .ddg,
};

pub const QueryCategory = enum {
    ja_general,
    en_general,
    tech,
    academic,
    domain_scoped,

    pub fn name(self: QueryCategory) []const u8 {
        return switch (self) {
            .ja_general => "ja_general",
            .en_general => "en_general",
            .tech => "tech",
            .academic => "academic",
            .domain_scoped => "domain_scoped",
        };
    }
};

pub const TimeRange = enum {
    any,
    day,
    week,
    month,
    year,

    pub fn fromStr(s: []const u8) ?TimeRange {
        if (std.ascii.eqlIgnoreCase(s, "day") or std.ascii.eqlIgnoreCase(s, "d")) return .day;
        if (std.ascii.eqlIgnoreCase(s, "week") or std.ascii.eqlIgnoreCase(s, "w")) return .week;
        if (std.ascii.eqlIgnoreCase(s, "month") or std.ascii.eqlIgnoreCase(s, "m")) return .month;
        if (std.ascii.eqlIgnoreCase(s, "year") or std.ascii.eqlIgnoreCase(s, "y")) return .year;
        return null;
    }

    /// Whether a date starting with `YYYY-MM-DD` is recent enough. Dates have no time of day, so
    /// `day` also accepts yesterday. Anything unreadable is not recent.
    pub fn contains(self: TimeRange, date: []const u8, now_sec: i64) bool {
        const days: i64 = switch (self) {
            .any => return true,
            .day => 1,
            .week => 7,
            .month => 31,
            .year => 366,
        };
        if (date.len < 10 or date[4] != '-' or date[7] != '-') return false;
        const cutoff: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(now_sec - days * std.time.s_per_day, 0)) };
        const year_day = cutoff.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        var buf: [16]u8 = undefined;
        const oldest = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 }) catch return false;
        return std.mem.order(u8, date[0..10], oldest) != .lt;
    }
};

pub const OutputFormat = enum {
    json,
    jsonl,
    urls,
    text,

    pub fn fromStr(s: []const u8) ?OutputFormat {
        if (std.ascii.eqlIgnoreCase(s, "json")) return .json;
        if (std.ascii.eqlIgnoreCase(s, "jsonl") or std.ascii.eqlIgnoreCase(s, "ndjson")) return .jsonl;
        if (std.ascii.eqlIgnoreCase(s, "urls") or std.ascii.eqlIgnoreCase(s, "urls-only")) return .urls;
        if (std.ascii.eqlIgnoreCase(s, "text") or std.ascii.eqlIgnoreCase(s, "compact")) return .text;
        return null;
    }
};

pub const EngineErrorKind = enum {
    blocked,
    rate_limited,
    cooldown,
    parser_broken,
    empty,
    timeout,
    network,
    /// The engine cannot do what the request asks for. Nothing was sent.
    unsupported,

    pub fn label(self: EngineErrorKind) []const u8 {
        return switch (self) {
            .blocked => "blocked",
            .rate_limited => "rate_limited",
            .cooldown => "cooldown",
            .parser_broken => "parser_broken",
            .empty => "empty",
            .timeout => "timeout",
            .network => "network",
            .unsupported => "unsupported",
        };
    }
};

/// When a search stops waiting for the engines that have not answered yet. Shared by all engines of one search.
pub const Deadline = struct {
    at_ms: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),

    /// Milliseconds on the monotonic clock.
    pub fn nowMs() i64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
    }

    /// Only ever moves the deadline earlier.
    pub fn bringForward(self: *Deadline, at_ms: i64) void {
        _ = self.at_ms.fetchMin(at_ms, .monotonic);
    }

    pub fn leftMs(self: *const Deadline) i64 {
        return self.at_ms.load(.monotonic) -| nowMs();
    }
};

/// The browser that a request to a search page looks like: its TLS and HTTP/2 traits and its headers. Desktop browsers
/// only, because the engines answer a phone with another page.
pub const Identity = enum {
    chrome,
    firefox,
    safari,

    /// The one to try after this one was refused.
    pub fn next(self: Identity) Identity {
        return switch (self) {
            .chrome => .firefox,
            .firefox => .safari,
            .safari => .chrome,
        };
    }
};

pub const SearchRequest = struct {
    query: []const u8,
    max_results: usize = 10,
    max_per_domain: usize = 2,
    /// Optional total character budget for ranked snippets (0 = unlimited).
    max_chars: usize = 0,
    language: ?[]const u8 = null,
    time_range: TimeRange = .any,
    engines: []const EngineId = &.{},
    include_domains: []const []const u8 = &.{},
    exclude_domains: []const []const u8 = &.{},
    format: OutputFormat = .json,
    explain: bool = false,
    no_cache: bool = false,
    /// Ask yahoo_jp a second time when that helps: see `router.secondQuery`.
    second_query: bool = true,
    timeout_ms: u31 = 6_000,
    /// Set by `runner.zig`. Engines pass it on to the HTTP client.
    deadline: ?*const Deadline = null,
    proxy: ?[]const u8 = null,
    github_token: ?[]const u8 = null,
    marginalia_api_key: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    /// Per-engine Cookie header injected by `runner.zig` from `guard.zig` (never logged).
    cookie_header: ?[]const u8 = null,
    /// Set by `runner.zig`: the browser this engine answered last.
    identity: Identity = .chrome,
    /// Per-engine session/CSRF token injected by `runner.zig` from `guard.zig` (e.g., Startpage `sc`).
    session_token: ?[]const u8 = null,
};

pub const RawResult = struct {
    url: []const u8,
    title: []const u8,
    content: []const u8,
    engine: EngineId,
    /// 1-based position within the upstream engine.
    position: usize,
    published_date: ?[]const u8 = null,
    /// The host of the page, when `url` is a redirect of the engine that hides it. Empty otherwise.
    host: []const u8 = "",
    /// Found by the second question, see `router.secondQuery`. It is ranked as a list of its own.
    from_second_query: bool = false,
};

pub const EngineFailure = struct {
    engine: EngineId,
    kind: EngineErrorKind,
    detail: []const u8,
    http_status: u16 = 0,
    elapsed_ms: u64 = 0,
    retry_after_sec: i64 = 0,
    /// What a search that was stopped halfway had already received, so that the next one starts from there.
    set_cookies: []const []const u8 = &.{},
    session_token: ?[]const u8 = null,
};

pub const EngineOutcome = union(enum) {
    ok: struct {
        results: []const RawResult,
        elapsed_ms: u64,
        set_cookies: []const []const u8 = &.{},
        session_token: ?[]const u8 = null,
    },
    err: EngineFailure,
};

pub const RankedResult = struct {
    rank: usize,
    url: []const u8,
    title: []const u8,
    content: []const u8,
    engine: EngineId,
    engines: []const EngineId,
    positions: []const usize,
    score: f64,
    category: []const u8,
    domain: []const u8,
    published_date: ?[]const u8 = null,
};

pub const SearchResponse = struct {
    query: []const u8,
    category: QueryCategory,
    elapsed_ms: u64,
    results: []const RankedResult,
    engines_ok: []const EngineId,
    failures: []const EngineFailure,
};

test "engine id round-trip" {
    const t = std.testing;
    for (all_engines) |id| {
        try t.expectEqual(id, EngineId.fromName(id.name()).?);
    }
    try t.expectEqual(EngineId.ddg, EngineId.fromName("duckduckgo").?);
    try t.expectEqual(EngineId.yahoo_jp, EngineId.fromName("yahoo").?);
    try t.expect(EngineId.fromName("unknown") == null);
}

test "freshness keeps dates inside the window only" {
    const t = std.testing;
    const now: i64 = 1_798_329_600; // 2026-12-27T00:00:00Z
    try t.expect(TimeRange.day.contains("2026-12-26T09:00:00Z", now));
    try t.expect(!TimeRange.day.contains("2026-12-25", now));
    try t.expect(TimeRange.week.contains("2026-12-20", now));
    try t.expect(!TimeRange.week.contains("2026-12-19", now));
    try t.expect(!TimeRange.year.contains("2025", now));
    try t.expect(TimeRange.any.contains("", now));
}
