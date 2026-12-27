//! Zero-HTTP, 0ms local Official Documentation & Public Portal Resolver (`doc_catalog`).
//! Resolves canonical primary-source documentation URLs (languages, systems, OSS specs,
//! Japanese public agencies) directly in-memory without rate limits or network latency.

const std = @import("std");
const types = @import("../types.zig");

const CatalogEntry = struct {
    url: []const u8,
    title: []const u8,
    content: []const u8,
    /// Primary entity anchors (at least one must match, or >= 2 secondary keywords).
    anchors: []const []const u8,
    /// Additional disambiguating / boosting keywords.
    keywords: []const []const u8 = &.{},
};

const catalog = [_]CatalogEntry{
    // Languages & Compilers
    .{
        .url = "https://ziglang.org/documentation/master/",
        .title = "Zig Programming Language Documentation (Official)",
        .content = "Official Zig language reference, standard library, comptime, allocators, and build system documentation.",
        .anchors = &.{ "ziglang", "zig " },
        .keywords = &.{ "zig", "std.io", "build.zig", "comptime", "allocator", "documentation", "docs" },
    },
    .{
        .url = "https://doc.rust-lang.org/std/",
        .title = "Rust Standard Library Documentation (doc.rust-lang.org)",
        .content = "Official Rust standard library API reference covering ownership, traits, collections, and async primitives.",
        .anchors = &.{ "rust-lang", "rustc", "rust " },
        .keywords = &.{ "rust", "std::", "borrow", "lifetime", "trait", "async", "cargo", "docs" },
    },
    .{
        .url = "https://doc.rust-lang.org/cargo/",
        .title = "The Cargo Book — Official Rust Package Manager Guide",
        .content = "Official documentation for Cargo manifest format, workspaces, build scripts, profiles, and dependency resolution.",
        .anchors = &.{ "cargo ", "cargo.toml" },
        .keywords = &.{ "rust", "build", "workspace", "crate", "manifest", "error" },
    },
    .{
        .url = "https://docs.rs/tokio/latest/tokio/",
        .title = "tokio - Official Rust Async Runtime Documentation (docs.rs)",
        .content = "Official API reference for Tokio runtime, tasks, spawn, channels, select!, timers, and async I/O.",
        .anchors = &.{"tokio"},
        .keywords = &.{ "runtime", "spawn", "async", "rust", "task", "channel", "select" },
    },
    .{
        .url = "https://docs.python.org/3/",
        .title = "Python 3 Official Documentation (docs.python.org)",
        .content = "Official Python 3 language reference, library reference, asyncio, typing, and packaging tutorials.",
        .anchors = &.{ "python ", "cpython", "asyncio" },
        .keywords = &.{ "python", "pip", "venv", "typing", "docs", "documentation", "3." },
    },
    .{
        .url = "https://go.dev/doc/",
        .title = "Go Official Documentation (go.dev)",
        .content = "Official Go programming language specification, Effective Go, standard library, and module reference.",
        .anchors = &.{ "golang", "go.dev", "goroutine" },
        .keywords = &.{ "go", "channel", "context", "module", "docs" },
    },
    .{
        .url = "https://en.cppreference.com/",
        .title = "cppreference.com — C and C++ Standard Library Reference",
        .content = "Comprehensive C and C++ standard library reference covering atomics, memory order, concurrency, and templates.",
        .anchors = &.{ "c++", "cppreference", "std::atomic", "spsc" },
        .keywords = &.{ "atomic", "memory_order", "lock free", "ring buffer", "mutex", "template", "c++20", "c++23" },
    },
    .{
        .url = "https://www.typescriptlang.org/docs/",
        .title = "TypeScript Official Documentation",
        .content = "Official TypeScript handbook, tsconfig reference, type narrowing, generics, and utility types.",
        .anchors = &.{ "typescript", "tsconfig" },
        .keywords = &.{ "type", "generic", "interface", "compiler", "docs" },
    },
    .{
        .url = "https://nodejs.org/api/",
        .title = "Node.js Official API Documentation",
        .content = "Official Node.js runtime API documentation for fs, http, streams, worker_threads, and crypto.",
        .anchors = &.{ "node.js", "nodejs" },
        .keywords = &.{ "stream", "buffer", "esm", "npm", "api", "docs" },
    },

    // Systems, Linux, Networking & Databases
    .{
        .url = "https://curl.se/libcurl/c/CURLOPT_WRITEFUNCTION.html",
        .title = "CURLOPT_WRITEFUNCTION — Official libcurl Documentation (curl.se)",
        .content = "Official libcurl C API reference for CURLOPT_WRITEFUNCTION callback signature, userdata, and return value.",
        .anchors = &.{"curlopt_writefunction"},
        .keywords = &.{ "libcurl", "curl", "callback", "write", "documentation" },
    },
    .{
        .url = "https://curl.se/libcurl/c/",
        .title = "libcurl C API Official Documentation (curl.se)",
        .content = "Official libcurl easy, multi, share interface documentation, curl_easy_setopt options, and examples.",
        .anchors = &.{ "libcurl", "curl_easy_setopt", "curlopt_" },
        .keywords = &.{ "curl", "http", "tls", "c", "documentation", "docs" },
    },
    .{
        .url = "https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html",
        .title = "systemd.service — Official systemd Manual Page (freedesktop.org)",
        .content = "Official systemd.service(5) manual covering Unit, Service, ExecStart, Restart, RestartSec, and sandboxing directives.",
        .anchors = &.{ "systemd.service", "systemd", "restartsec" },
        .keywords = &.{ "man", "service", "restart", "execstart", "unit", "linux", "daemon" },
    },
    .{
        .url = "https://man7.org/linux/man-pages/",
        .title = "Linux man-pages Official Online Reference (man7.org)",
        .content = "Official Linux manual pages for syscalls, epoll, io_uring, mmap, pthread, sockets, and POSIX APIs.",
        .anchors = &.{ "epoll", "io_uring", "man7", "mmap", "futex", "pthreads" },
        .keywords = &.{ "linux", "syscall", "man", "kernel", "posix", "socket" },
    },
    .{
        .url = "https://www.sqlite.org/wal.html",
        .title = "Write-Ahead Logging (WAL) — Official SQLite Documentation",
        .content = "Official SQLite documentation explaining WAL mode, checkpointing, concurrent readers, busy_timeout, and durability.",
        .anchors = &.{ "sqlite wal", "write-ahead logging" },
        .keywords = &.{ "sqlite", "wal", "checkpoint", "busy_timeout", "pragma", "lock" },
    },
    .{
        .url = "https://www.sqlite.org/docs.html",
        .title = "SQLite Official Documentation (sqlite.org)",
        .content = "Official SQLite C API, SQL syntax, PRAGMA statements, FTS5 full-text search, and query planner reference.",
        .anchors = &.{"sqlite"},
        .keywords = &.{ "pragma", "fts5", "wal", "sql", "database", "docs", "c api" },
    },
    .{
        .url = "https://www.postgresql.org/docs/current/",
        .title = "PostgreSQL Official Documentation (postgresql.org)",
        .content = "Official PostgreSQL manual covering SQL reference, MVCC, indexing (GIN/GiST/BRIN), EXPLAIN, and vacuuming.",
        .anchors = &.{ "postgresql", "postgres" },
        .keywords = &.{ "mvcc", "index", "vacuum", "explain", "sql", "jsonb", "docs" },
    },
    .{
        .url = "https://docs.docker.com/",
        .title = "Docker Official Documentation (docs.docker.com)",
        .content = "Official Docker documentation for Dockerfile reference, Compose, BuildKit, networking, and multi-stage builds.",
        .anchors = &.{ "docker", "dockerfile" },
        .keywords = &.{ "compose", "container", "buildkit", "image", "volume", "docs" },
    },
    .{
        .url = "https://kubernetes.io/docs/home/",
        .title = "Kubernetes Official Documentation (kubernetes.io)",
        .content = "Official Kubernetes documentation for Pods, Deployments, Services, Ingress, RBAC, and kubectl reference.",
        .anchors = &.{ "kubernetes", "kubectl", "k8s" },
        .keywords = &.{ "pod", "deployment", "service", "ingress", "helm", "cluster", "docs" },
    },
    .{
        .url = "https://git-scm.com/docs",
        .title = "Git Official Reference Documentation (git-scm.com)",
        .content = "Official Git command reference for rebase, bisect, worktree, cherry-pick, submodules, and internals.",
        .anchors = &.{ "git rebase", "git bisect", "git worktree", "git-scm" },
        .keywords = &.{ "git", "branch", "merge", "commit", "conflict", "docs" },
    },
    .{
        .url = "https://nginx.org/en/docs/",
        .title = "NGINX Official Documentation (nginx.org)",
        .content = "Official NGINX HTTP server and reverse proxy configuration reference, upstream, TLS, and rate limiting.",
        .anchors = &.{"nginx"},
        .keywords = &.{ "proxy", "upstream", "ssl", "tls", "config", "location", "docs" },
    },
    .{
        .url = "https://docs.openssl.org/",
        .title = "OpenSSL Official Documentation (docs.openssl.org)",
        .content = "Official OpenSSL manual pages for TLS 1.3, X.509 certificates, EVP crypto APIs, and CLI commands.",
        .anchors = &.{"openssl"},
        .keywords = &.{ "tls", "ssl", "x509", "certificate", "evp", "crypto", "docs" },
    },

    // AI, Protocols & Modern Web Frameworks
    .{
        .url = "https://modelcontextprotocol.io/specification",
        .title = "Model Context Protocol (MCP) Official Specification",
        .content = "Official MCP specification covering JSON-RPC 2.0 lifecycle, stdio and Streamable HTTP transports, tools, resources, and prompts.",
        .anchors = &.{ "model context protocol", "mcp specification", "mcp stdio" },
        .keywords = &.{ "mcp", "stdio", "transport", "json-rpc", "tools", "specification", "protocol" },
    },
    .{
        .url = "https://docs.pytorch.org/docs/stable/",
        .title = "PyTorch Official Documentation (pytorch.org)",
        .content = "Official PyTorch API reference for torch.nn, autograd, torch.compile, distributed training, and CUDA tensors.",
        .anchors = &.{"pytorch"},
        .keywords = &.{ "torch", "tensor", "autograd", "cuda", "compile", "transformer", "docs" },
    },
    .{
        .url = "https://react.dev/reference/react",
        .title = "React Official Reference Documentation (react.dev)",
        .content = "Official React documentation for Hooks, Server Components, transitions, and concurrent rendering.",
        .anchors = &.{ "react ", "react.dev", "useeffect", "usestate" },
        .keywords = &.{ "react", "hooks", "component", "jsx", "dom", "docs" },
    },
    .{
        .url = "https://nextjs.org/docs",
        .title = "Next.js Official Documentation (nextjs.org)",
        .content = "Official Next.js App Router, Server Actions, caching, middleware, and deployment documentation.",
        .anchors = &.{ "next.js", "nextjs" },
        .keywords = &.{ "app router", "ssr", "rsc", "middleware", "vercel", "docs" },
    },
    .{
        .url = "https://llvm.org/docs/",
        .title = "LLVM Official Documentation (llvm.org)",
        .content = "Official LLVM Language Reference Manual, compiler passes, MLIR, and backend target guides.",
        .anchors = &.{"llvm"},
        .keywords = &.{ "ir", "clang", "compiler", "pass", "jit", "mlir", "docs" },
    },
    .{
        .url = "https://webassembly.github.io/spec/core/",
        .title = "WebAssembly Core Specification (W3C Official)",
        .content = "Official WebAssembly core specification covering binary format, validation, execution semantics, and WASI.",
        .anchors = &.{ "webassembly", "wasm" },
        .keywords = &.{ "wasi", "spec", "specification", "memory", "module", "runtime" },
    },

    // Japanese Official Government & Public Portals
    .{
        .url = "https://www.nta.go.jp/taxes/shiraberu/taxanswer/shotoku/1120.htm",
        .title = "No.1120 医療費を支払ったとき（医療費控除）｜国税庁",
        .content = "国税庁タックスアンサー公式ページ。医療費控除の対象となる要件、計算方法、確定申告の手続きを解説。",
        .anchors = &.{"医療費控除"},
        .keywords = &.{ "確定申告", "国税庁", "所得税", "控除", "やり方", "領収書" },
    },
    .{
        .url = "https://www.nta.go.jp/taxes/shiraberu/shinkoku/kakutei.htm",
        .title = "確定申告特集・手引き｜国税庁公式",
        .content = "国税庁の確定申告公式ポータル。e-Taxでの電子申告、マイナンバーカード連携、申告期限・必要書類の案内。",
        .anchors = &.{ "確定申告", "e-tax" },
        .keywords = &.{ "国税庁", "所得税", "控除", "還付", "青色申告", "やり方" },
    },
    .{
        .url = "https://www.nta.go.jp/taxes/shiraberu/zeimokubetsu/shohi/keigenzeiritsu/invoice.htm",
        .title = "インボイス制度（適格請求書等保存方式）特設サイト｜国税庁",
        .content = "国税庁のインボイス制度公式案内。適格請求書発行事業者の登録申請、2割特例、仕入税額控除の要件。",
        .anchors = &.{ "インボイス", "適格請求書" },
        .keywords = &.{ "消費税", "国税庁", "登録", "個人事業主", "免税事業者" },
    },
    .{
        .url = "https://www.soumu.go.jp/main_sosiki/jichi_zeisei/czaisei/czaisei_seido/furusato/about/",
        .title = "ふるさと納税ポータルサイト｜総務省公式",
        .content = "総務省によるふるさと納税制度の公式解説。控除上限額の目安、ワンストップ特例制度、確定申告の手続き。",
        .anchors = &.{"ふるさと納税"},
        .keywords = &.{ "ワンストップ", "控除", "上限", "総務省", "住民税", "確定申告" },
    },
    .{
        .url = "https://www.fsa.go.jp/policy/nisa2/",
        .title = "NISA特設ウェブサイト｜金融庁公式",
        .content = "金融庁による新しいNISA制度の公式ガイド。つみたて投資枠・成長投資枠の年間上限、非課税保有限度額1800万円。",
        .anchors = &.{ "新nisa", "nisa" },
        .keywords = &.{ "つみたて", "成長投資枠", "金融庁", "非課税", "上限", "投資信託" },
    },
    .{
        .url = "https://myna.go.jp/",
        .title = "マイナポータル｜デジタル庁公式",
        .content = "デジタル庁運営のマイナポータル。マイナンバーカードの健康保険証利用、公金受取口座、各種行政手続きのオンライン申請。",
        .anchors = &.{ "マイナポータル", "マイナンバーカード", "マイナ保険証" },
        .keywords = &.{ "デジタル庁", "申請", "電子証明書", "更新", "保険証" },
    },
    .{
        .url = "https://laws.e-gov.go.jp/",
        .title = "e-Gov法令検索｜デジタル庁公式",
        .content = "デジタル庁が提供する日本の憲法・法律・政令・省令の公式法令データベース検索ポータル。",
        .anchors = &.{ "e-gov", "法令検索", "労働基準法", "民法", "所得税法", "著作権法", "個人情報保護法" },
        .keywords = &.{ "法律", "条文", "改正", "法令", "デジタル庁" },
    },
    .{
        .url = "https://www.nenkin.go.jp/",
        .title = "日本年金機構 公式サイト",
        .content = "国民年金・厚生年金保険の加入手続き、ねんきんネット、免除・納付猶予、老齢年金受給手続きの公式案内。",
        .anchors = &.{ "国民年金", "厚生年金", "ねんきんネット", "年金機構" },
        .keywords = &.{ "年金", "免除", "受給", "繰下げ", "手続き" },
    },
    .{
        .url = "https://www.jma.go.jp/jma/index.html",
        .title = "気象庁 公式サイト",
        .content = "気象庁による天気予報、台風情報、地震・津波情報、気象警報・注意報、火山情報の公式発表。",
        .anchors = &.{ "気象庁", "台風情報", "地震情報", "津波警報" },
        .keywords = &.{ "天気", "警報", "地震", "台風", "火山" },
    },
    .{
        .url = "https://www.ipa.go.jp/security/",
        .title = "情報セキュリティ｜IPA 独立行政法人 情報処理推進機構",
        .content = "IPA公式の脆弱性対策情報、情報セキュリティ10大脅威、中小企業向けセキュリティガイドライン。",
        .anchors = &.{ "ipa セキュリティ", "情報セキュリティ10大脅威", "jvn" },
        .keywords = &.{ "脆弱性", "セキュリティ", "ipa", "サイバー", "ガイドライン" },
    },
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const ScoredMatch = struct {
    entry: *const CatalogEntry,
    score: usize,
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const items = try matchCatalog(arena, req.query, @min(@max(req.max_results, 3), 5));
    if (items.len == 0) {
        return .{ .err = .{
            .engine = .doc_catalog,
            .kind = .empty,
            .detail = "no catalog entry matched",
            .http_status = 200,
            .elapsed_ms = 0,
        } };
    }
    return .{ .ok = .{
        .results = items,
        .elapsed_ms = 0,
    } };
}

pub fn matchCatalog(arena: std.mem.Allocator, query: []const u8, limit: usize) ![]types.RawResult {
    // Pad query with trailing space so word-boundary anchors like "zig " or "rust " match at end-of-query too.
    const padded = try std.fmt.allocPrint(arena, "{s} ", .{query});

    var matches: std.ArrayList(ScoredMatch) = .empty;
    for (&catalog) |*entry| {
        var anchor_hits: usize = 0;
        var anchor_chars: usize = 0;
        for (entry.anchors) |anc| {
            if (containsIgnoreCase(padded, anc)) {
                anchor_hits += 1;
                anchor_chars += anc.len;
            }
        }
        var kw_hits: usize = 0;
        for (entry.keywords) |kw| {
            if (containsIgnoreCase(padded, kw)) kw_hits += 1;
        }
        // Require either a primary anchor match OR >= 3 secondary keyword matches (prevents false positives).
        if (anchor_hits == 0 and kw_hits < 3) continue;
        // Specificity-weighted score: longer exact anchors (e.g. `curlopt_writefunction`) beat generic parent pages.
        const score = (anchor_hits * 10) + (anchor_chars * 2) + (kw_hits * 2);
        try matches.append(arena, .{ .entry = entry, .score = score });
    }

    if (matches.items.len == 0) return &.{};

    std.mem.sort(ScoredMatch, matches.items, {}, struct {
        fn lessThan(_: void, a: ScoredMatch, b: ScoredMatch) bool {
            return a.score > b.score;
        }
    }.lessThan);

    var out: std.ArrayList(types.RawResult) = .empty;
    for (matches.items) |m| {
        if (out.items.len >= limit) break;
        try out.append(arena, .{
            .url = try arena.dupe(u8, m.entry.url),
            .title = try arena.dupe(u8, m.entry.title),
            .content = try arena.dupe(u8, m.entry.content),
            .engine = .doc_catalog,
            .position = out.items.len + 1,
        });
    }
    return out.toOwnedSlice(arena);
}

test "doc_catalog resolves official docs and Japanese public portals with zero false positives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const r1 = try matchCatalog(alloc, "libcurl CURLOPT_WRITEFUNCTION documentation", 5);
    try std.testing.expect(r1.len >= 1);
    try std.testing.expectEqualStrings("https://curl.se/libcurl/c/CURLOPT_WRITEFUNCTION.html", r1[0].url);

    const r2 = try matchCatalog(alloc, "systemd.service man page RestartSec", 5);
    try std.testing.expect(r2.len >= 1);
    try std.testing.expectEqualStrings("https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html", r2[0].url);

    const r3 = try matchCatalog(alloc, "確定申告 医療費控除 やり方", 5);
    try std.testing.expect(r3.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, r3[0].url, "nta.go.jp") != null);

    const r4 = try matchCatalog(alloc, "random unrelated banana recipe", 5);
    try std.testing.expectEqual(@as(usize, 0), r4.len);
}
