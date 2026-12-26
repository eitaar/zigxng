//! Pure-function query classifier, engine router, and per-category weight table.
//! Zero I/O and zero heap allocation.

const std = @import("std");
const types = @import("types.zig");

pub const RoutePlan = struct {
    category: types.QueryCategory,
    is_japanese: bool,
    primary_buf: [16]types.EngineId = undefined,
    primary_len: usize = 0,
    fallback_buf: [8]types.EngineId = undefined,
    fallback_len: usize = 0,

    pub fn primary(self: *const RoutePlan) []const types.EngineId {
        return self.primary_buf[0..self.primary_len];
    }

    pub fn fallback(self: *const RoutePlan) []const types.EngineId {
        return self.fallback_buf[0..self.fallback_len];
    }

    /// Keeps only engines that honour `--freshness`, and asks Google News too, unless it is already asked.
    fn requireFreshness(self: *RoutePlan) void {
        self.primary_len = keepFresh(self.primary_buf[0..self.primary_len]);
        self.fallback_len = keepFresh(self.fallback_buf[0..self.fallback_len]);
        const news: types.EngineId = .google_news;
        if (self.category == .academic or std.mem.indexOfScalar(types.EngineId, self.primary(), news) != null) return;
        if (std.mem.indexOfScalar(types.EngineId, self.fallback(), news)) |i| {
            std.mem.copyForwards(types.EngineId, self.fallback_buf[i .. self.fallback_len - 1], self.fallback_buf[i + 1 .. self.fallback_len]);
            self.fallback_len -= 1;
        }
        self.primary_buf[self.primary_len] = news;
        self.primary_len += 1;
    }

    fn keepFresh(list: []types.EngineId) usize {
        var n: usize = 0;
        for (list) |engine| {
            if (engine.freshness() == .unsupported) continue;
            list[n] = engine;
            n += 1;
        }
        return n;
    }

    fn setPrimary(self: *RoutePlan, list: []const types.EngineId) void {
        const n = @min(list.len, self.primary_buf.len);
        @memcpy(self.primary_buf[0..n], list[0..n]);
        self.primary_len = n;
    }

    fn setFallback(self: *RoutePlan, list: []const types.EngineId) void {
        const n = @min(list.len, self.fallback_buf.len);
        @memcpy(self.fallback_buf[0..n], list[0..n]);
        self.fallback_len = n;
    }
};

/// Returns true if the UTF-8 query contains Hiragana, Katakana, or CJK Unified Ideographs.
pub fn containsJapanese(s: []const u8) bool {
    var it = (std.unicode.Utf8View.init(s) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if ((cp >= 0x3040 and cp <= 0x309F) or // Hiragana
            (cp >= 0x30A0 and cp <= 0x30FF) or // Katakana
            (cp >= 0x4E00 and cp <= 0x9FFF) or // CJK Unified Ideographs
            (cp >= 0xFF66 and cp <= 0xFF9D)) // Halfwidth Katakana
        {
            return true;
        }
    }
    return false;
}

const tech_keywords = [_][]const u8{
    "zig",   "rust",      "cargo",     "github",     "git",      "python",
    "npm",   "crate",     "error",     "exception",  "segfault", "compiler",
    "api",   "sdk",       "mcp",       "sqlite",     "http",     "tls",
    "linux", "glibc",     "docker",    "kubernetes", "std.",     "::",
    "docs",  "benchmark", "algorithm", "regex",      "json",     "cli",
};

pub fn looksTechnical(query: []const u8) bool {
    if (std.mem.indexOf(u8, query, "::") != null or
        std.mem.indexOf(u8, query, "->") != null or
        std.mem.indexOf(u8, query, "--") != null)
    {
        return true;
    }
    var lower_buf: [256]u8 = undefined;
    const n = @min(query.len, lower_buf.len);
    for (0..n) |i| lower_buf[i] = std.ascii.toLower(query[i]);
    const lower = lower_buf[0..n];

    for (tech_keywords) |kw| {
        if (std.mem.indexOf(u8, lower, kw) != null) return true;
    }
    return false;
}

const academic_keywords = [_][]const u8{
    "paper",             "arxiv",     "doi",     "survey",     "literature",
    "transformer",       "crispr",    "genome",  "clinical",   "theorem",
    "proof",             "retrieval", "neural",  "diffusion",  "meta-analysis",
    "citation",          "preprint",  "journal", "biomedical", "quantum",
    "mrna",              "vaccine",   "protein", "microbiome", "perovskite",
    "superconductivity", "tokamak",   "lensing", "dendrite",   "alphafold",
    "論文",
    "研究",
    "学会",
    "サーベイ",
    "査読",
};

const ja_law_keywords = [_][]const u8{
    "法",
    "法令",
    "法律",
    "条文",
    "控除",
    "確定申告",
    "税",
    "年金",
    "労働",
    "憲法",
    "民法",
    "著作権",
    "個人情報",
    "インボイス",
    "ふるさと納税",
    "マイナンバー",
};

pub fn looksLegalJa(query: []const u8) bool {
    for (ja_law_keywords) |kw| {
        if (std.mem.indexOf(u8, query, kw) != null) return true;
    }
    return false;
}

pub fn looksAcademic(query: []const u8) bool {
    var lower_buf: [256]u8 = undefined;
    const n = @min(query.len, lower_buf.len);
    for (0..n) |i| lower_buf[i] = std.ascii.toLower(query[i]);
    const lower = lower_buf[0..n];

    for (academic_keywords) |kw| {
        if (std.mem.indexOf(u8, lower, kw) != null) return true;
    }
    return false;
}

pub fn hasSiteOperator(query: []const u8) bool {
    return std.mem.indexOf(u8, query, "site:") != null;
}

pub fn plan(req: types.SearchRequest) RoutePlan {
    const is_ja = if (req.language) |lang|
        std.ascii.startsWithIgnoreCase(lang, "ja")
    else
        containsJapanese(req.query);

    const category: types.QueryCategory = if (req.include_domains.len > 0 or hasSiteOperator(req.query))
        .domain_scoped
    else if (looksAcademic(req.query))
        .academic
    else if (looksTechnical(req.query))
        .tech
    else if (is_ja)
        .ja_general
    else
        .en_general;

    var rp: RoutePlan = .{ .category = category, .is_japanese = is_ja };

    if (req.engines.len > 0) {
        rp.setPrimary(req.engines);
        return rp;
    }

    switch (category) {
        .ja_general => {
            if (looksLegalJa(req.query)) {
                rp.setPrimary(&.{ .yahoo_jp, .doc_catalog, .egov_laws, .wikipedia });
                rp.setFallback(&.{ .startpage, .brave, .ddg, .google_news, .mwmbl });
            } else {
                rp.setPrimary(&.{ .yahoo_jp, .doc_catalog, .wikipedia });
                rp.setFallback(&.{ .startpage, .brave, .ddg, .google_news, .mwmbl });
            }
        },
        .en_general => {
            rp.setPrimary(&.{ .startpage, .brave, .mwmbl, .doc_catalog });
            rp.setFallback(&.{ .ddg, .wikipedia, .google_news, .mdn });
        },
        .tech => {
            if (is_ja) {
                rp.setPrimary(&.{ .yahoo_jp, .zenn, .qiita, .doc_catalog, .mdn, .stackexchange });
                rp.setFallback(&.{ .startpage, .brave, .mwmbl, .github, .ddg });
            } else {
                rp.setPrimary(&.{ .startpage, .brave, .doc_catalog, .mdn, .stackexchange });
                rp.setFallback(&.{ .mwmbl, .ddg, .github, .wikipedia, .dblp });
            }
        },
        .academic => {
            if (is_ja) {
                rp.setPrimary(&.{ .yahoo_jp, .arxiv, .openalex, .europepmc });
                rp.setFallback(&.{ .dblp, .startpage, .wikipedia, .ddg, .mwmbl });
            } else {
                rp.setPrimary(&.{ .arxiv, .openalex, .europepmc, .dblp });
                rp.setFallback(&.{ .startpage, .brave, .ddg, .wikipedia, .mwmbl });
            }
        },
        .domain_scoped => {
            if (is_ja) {
                rp.setPrimary(&.{ .yahoo_jp, .startpage, .brave });
                rp.setFallback(&.{ .ddg, .google_news, .mwmbl });
            } else {
                rp.setPrimary(&.{ .startpage, .brave, .mwmbl });
                rp.setFallback(&.{ .ddg, .google_news });
            }
        },
    }
    if (req.time_range != .any) rp.requireFreshness();
    return rp;
}

/// Weight used in Weighted RRF per (query category, engine).
pub fn weight(category: types.QueryCategory, engine: types.EngineId) f64 {
    return switch (category) {
        .ja_general => switch (engine) {
            .doc_catalog => 1.45,
            .google => 1.45,
            .yahoo_jp => 1.35,
            .startpage => 1.30,
            .ddg => 1.25,
            .egov_laws => 1.25,
            .bing => 1.15,
            .google_news => 1.10,
            .brave => 1.05,
            .mwmbl => 0.90,
            .mojeek => 0.85,
            .marginalia => 0.80,
            .wikipedia => 0.80,
            .zenn => 0.80,
            .qiita => 0.75,
            .mdn, .hackernews, .stackexchange, .arxiv, .openalex, .europepmc, .dblp, .github => 0.60,
        },
        .en_general => switch (engine) {
            .doc_catalog => 1.45,
            .google => 1.45,
            .startpage => 1.40,
            .ddg => 1.35,
            .brave => 1.30,
            .mwmbl => 1.15,
            .bing => 1.15,
            .wikipedia => 1.10,
            .google_news => 1.05,
            .mdn => 0.95,
            .mojeek => 0.90,
            .marginalia => 0.90,
            .hackernews, .stackexchange, .arxiv, .openalex, .europepmc, .dblp => 0.75,
            .yahoo_jp, .egov_laws, .zenn, .qiita => 0.70,
            .github => 0.55,
        },
        .tech => switch (engine) {
            .doc_catalog => 1.45,
            .google => 1.40,
            .startpage => 1.40,
            .ddg => 1.35,
            .mdn => 1.35,
            .brave => 1.35,
            .zenn => 1.35,
            .stackexchange => 1.30,
            .qiita => 1.25,
            .github => 1.25,
            .mwmbl => 1.15,
            .bing => 1.15,
            .yahoo_jp => 1.15,
            .dblp => 1.05,
            .hackernews => 1.00,
            .arxiv => 1.00,
            .openalex, .europepmc => 0.95,
            .marginalia => 0.95,
            .wikipedia => 0.90,
            .google_news => 0.85,
            .mojeek => 0.85,
            .egov_laws => 0.60,
        },
        .academic => switch (engine) {
            .doc_catalog => 1.35,
            .arxiv => 1.35,
            .openalex => 1.30,
            .europepmc => 1.30,
            .dblp => 1.30,
            .startpage => 1.25,
            .ddg => 1.20,
            .wikipedia => 1.20,
            .brave => 1.20,
            .google => 1.35,
            .mwmbl => 1.15,
            .bing => 1.05,
            .yahoo_jp => 1.10,
            .stackexchange, .mdn => 0.95,
            .hackernews, .github, .zenn, .qiita => 0.80,
            .google_news, .mojeek, .marginalia, .egov_laws => 0.75,
        },
        .domain_scoped => switch (engine) {
            .google => 1.40,
            .startpage => 1.35,
            .ddg => 1.30,
            .yahoo_jp => 1.20,
            .bing => 1.20,
            .brave => 1.20,
            .mwmbl => 1.15,
            .doc_catalog => 1.15,
            .google_news => 1.00,
            .mojeek, .marginalia => 0.95,
            .github, .stackexchange, .hackernews, .mdn, .arxiv, .openalex, .europepmc, .dblp, .egov_laws, .zenn, .qiita => 0.85,
            .wikipedia => 0.60,
        },
    };
}

test "classifies japanese, english, tech, and domain queries" {
    const t = std.testing;

    const ja = plan(.{ .query = "確定申告 医療費控除 やり方" });
    try t.expectEqual(types.QueryCategory.ja_general, ja.category);
    try t.expect(ja.is_japanese);
    try t.expectEqual(types.EngineId.yahoo_jp, ja.primary()[0]);
    try t.expectEqual(types.EngineId.doc_catalog, ja.primary()[1]);
    try t.expectEqual(types.EngineId.egov_laws, ja.primary()[2]);

    const tech_ja = plan(.{ .query = "Zig 0.17 std.Io 使い方" });
    try t.expectEqual(types.QueryCategory.tech, tech_ja.category);
    try t.expect(tech_ja.is_japanese);

    const tech_en = plan(.{ .query = "tokio runtime spawn" });
    try t.expectEqual(types.QueryCategory.en_general, tech_en.category);

    const tech_en2 = plan(.{ .query = "rust cargo build error" });
    try t.expectEqual(types.QueryCategory.tech, tech_en2.category);
    try t.expect(!tech_en2.is_japanese);

    const scoped = plan(.{ .query = "site:docs.rs tokio" });
    try t.expectEqual(types.QueryCategory.domain_scoped, scoped.category);

    const acad = plan(.{ .query = "attention is all you need transformer paper" });
    try t.expectEqual(types.QueryCategory.academic, acad.category);
    try t.expectEqual(types.EngineId.arxiv, acad.primary()[0]);
    try t.expectEqual(types.EngineId.openalex, acad.primary()[1]);
}

test "explicit engines override router" {
    const t = std.testing;
    const explicit = [_]types.EngineId{ .wikipedia, .github };
    const rp = plan(.{ .query = "確定申告", .engines = &explicit });
    try t.expectEqual(@as(usize, 2), rp.primary().len);
    try t.expectEqual(types.EngineId.wikipedia, rp.primary()[0]);
    try t.expectEqual(types.EngineId.github, rp.primary()[1]);
    try t.expectEqual(@as(usize, 0), rp.fallback().len);
}

test "with freshness, only engines that honour it are asked" {
    const t = std.testing;
    for ([_][]const u8{ "日銀 政策金利", "Rust 所有権 入門", "sourdough starter", "zig std.Io", "retrieval survey paper", "論文 拡散モデル" }) |query| {
        const rp = plan(.{ .query = query, .time_range = .day });
        try t.expect(rp.primary().len > 0);
        for (rp.primary()) |e| try t.expect(e.freshness() != .unsupported);
        for (rp.fallback()) |e| {
            try t.expect(e.freshness() != .unsupported);
            try t.expect(std.mem.indexOfScalar(types.EngineId, rp.primary(), e) == null);
        }
    }
    const news = plan(.{ .query = "日銀 政策金利", .time_range = .day });
    try t.expect(std.mem.indexOfScalar(types.EngineId, news.primary(), .google_news) != null);
}
