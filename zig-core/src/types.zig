//! Core data types shared across ZigXNG modules.
//! Informed by SearXNG / RustXNG JSON schemas with typed failures (zero fake-success).

const std = @import("std");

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

    pub fn label(self: EngineErrorKind) []const u8 {
        return switch (self) {
            .blocked => "blocked",
            .rate_limited => "rate_limited",
            .cooldown => "cooldown",
            .parser_broken => "parser_broken",
            .empty => "empty",
            .timeout => "timeout",
            .network => "network",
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
    /// Enable automatic classical sub-query fan-out on fast keyless engines (comparison/JP-EN/long queries).
    fanout: bool = true,
    timeout_ms: u31 = 6_000,
    proxy: ?[]const u8 = null,
    github_token: ?[]const u8 = null,
    marginalia_api_key: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    /// Per-engine Cookie header injected by `runner.zig` from `guard.zig` (never logged).
    cookie_header: ?[]const u8 = null,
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
};

pub const EngineFailure = struct {
    engine: EngineId,
    kind: EngineErrorKind,
    detail: []const u8,
    http_status: u16 = 0,
    elapsed_ms: u64 = 0,
    retry_after_sec: i64 = 0,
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
