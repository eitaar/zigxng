//! CLI argument parser for `zigxng`.

const std = @import("std");
const types = @import("types.zig");

pub const usage =
    \\ZigXNG — zero-Chrome, user-safe metasearch engine for AI agents (pairs with Zrawl)
    \\
    \\Usage:
    \\  zigxng search <query> [options]
    \\  zigxng check-engines [--json] [--timeout-ms N]
    \\  zigxng mcp [--timeout-ms N] [--proxy URL] [--state-dir PATH]
    \\  zigxng serve [--bind 127.0.0.1] [--port 19104] [--timeout-ms N] [--proxy URL] [--state-dir PATH]
    \\  zigxng --help | --version
    \\
    \\Options:
    \\  --format json|jsonl|urls|text   Output format (default: json)
    \\  --json, --jsonl, --urls-only    Shorthand format flags
    \\  --max-results N                 Maximum ranked results (default: 10)
    \\  --max-per-domain N              Max results per domain, 0 disables (default: 2)
    \\  --max-chars N                   Total snippet character budget, 0 disables (default: 0)
    \\  --engines LIST                  Comma-separated engines (yahoo_jp,zenn,qiita,bing,brave,mwmbl,mdn,doc_catalog,startpage,google_news,mojeek,marginalia,hackernews,stackexchange,arxiv,openalex,europepmc,dblp,egov_laws,wikipedia,github,google,ddg)
    \\  --lang CODE                     Language hint (e.g. ja, en)
    \\  --freshness day|week|month|year Time range filter
    \\  --include-domains LIST          Comma-separated allowed domains
    \\  --exclude-domains LIST          Comma-separated excluded domains
    \\  --timeout-ms N                  Per-engine HTTP timeout in ms (default: 12000)
    \\  --proxy URL                     HTTP/SOCKS proxy URL
    \\  --no-cache                      Bypass short-lived query result cache (circuit breaker stays active)
    \\  --no-second-query               Do not ask a second time for the documentation or the key words
    \\  --state-dir PATH                Override SQLite state/cache directory (or ZIGXNG_STATE_DIR)
    \\  --explain                       Include category/routing metadata in output
    \\
;

pub const Command = union(enum) {
    help,
    version,
    search: types.SearchRequest,
    check_engines: struct {
        json: bool = false,
        timeout_ms: u31 = 10_000,
        proxy: ?[]const u8 = null,
        github_token: ?[]const u8 = null,
        marginalia_api_key: ?[]const u8 = null,
        state_dir: ?[]const u8 = null,
    },
    mcp: struct {
        timeout_ms: u31 = 12_000,
        proxy: ?[]const u8 = null,
        github_token: ?[]const u8 = null,
        marginalia_api_key: ?[]const u8 = null,
        state_dir: ?[]const u8 = null,
    },
    serve: struct {
        bind: []const u8 = "127.0.0.1",
        port: u16 = 19104,
        timeout_ms: u31 = 12_000,
        proxy: ?[]const u8 = null,
        github_token: ?[]const u8 = null,
        marginalia_api_key: ?[]const u8 = null,
        state_dir: ?[]const u8 = null,
    },
};

pub const ParseError = error{
    OutOfMemory,
    MissingQuery,
    MissingValue,
    UnknownCommand,
    UnknownOption,
    InvalidValue,
};

pub fn parse(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    github_token: ?[]const u8,
    marginalia_api_key: ?[]const u8,
    default_proxy: ?[]const u8,
    default_state_dir: ?[]const u8,
) ParseError!Command {
    if (args.len == 0) return .help;
    const first = args[0];
    if (std.mem.eql(u8, first, "--version")) return .version;
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "help")) {
        return .help;
    }

    if (std.mem.eql(u8, first, "mcp")) {
        var timeout_ms: u31 = 12_000;
        var proxy = default_proxy;
        var state_dir = default_state_dir;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--timeout-ms")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                timeout_ms = std.fmt.parseInt(u31, args[i], 10) catch return error.InvalidValue;
            } else if (std.mem.eql(u8, a, "--proxy")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                proxy = args[i];
            } else if (std.mem.eql(u8, a, "--state-dir")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                state_dir = args[i];
            } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                return .help;
            } else {
                return error.UnknownOption;
            }
        }
        return .{ .mcp = .{
            .timeout_ms = timeout_ms,
            .proxy = proxy,
            .github_token = github_token,
            .marginalia_api_key = marginalia_api_key,
            .state_dir = state_dir,
        } };
    }

    if (std.mem.eql(u8, first, "serve")) {
        var cmd: Command = .{ .serve = .{
            .proxy = default_proxy,
            .github_token = github_token,
            .marginalia_api_key = marginalia_api_key,
            .state_dir = default_state_dir,
        } };
        const cfg = &cmd.serve;
        var i: usize = 1;
        while (i < args.len) : (i += 2) {
            const a = args[i];
            if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return .help;
            const value: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
            if (std.mem.eql(u8, a, "--bind")) {
                cfg.bind = value orelse return error.MissingValue;
            } else if (std.mem.eql(u8, a, "--port")) {
                cfg.port = std.fmt.parseInt(u16, value orelse return error.MissingValue, 10) catch return error.InvalidValue;
                if (cfg.port == 0) return error.InvalidValue;
            } else if (std.mem.eql(u8, a, "--timeout-ms")) {
                cfg.timeout_ms = std.fmt.parseInt(u31, value orelse return error.MissingValue, 10) catch return error.InvalidValue;
            } else if (std.mem.eql(u8, a, "--proxy")) {
                cfg.proxy = value orelse return error.MissingValue;
            } else if (std.mem.eql(u8, a, "--state-dir")) {
                cfg.state_dir = value orelse return error.MissingValue;
            } else if (std.mem.eql(u8, a, "--profile")) {
                // RustXNG launchers pass a profile; ZigXNG has none.
                _ = value orelse return error.MissingValue;
            } else {
                return error.UnknownOption;
            }
        }
        return cmd;
    }

    if (std.mem.eql(u8, first, "check-engines")) {
        var json = false;
        var timeout_ms: u31 = 10_000;
        var proxy = default_proxy;
        var state_dir = default_state_dir;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--timeout-ms")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                timeout_ms = std.fmt.parseInt(u31, args[i], 10) catch return error.InvalidValue;
            } else if (std.mem.eql(u8, a, "--proxy")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                proxy = args[i];
            } else if (std.mem.eql(u8, a, "--state-dir")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                state_dir = args[i];
            } else {
                return error.UnknownOption;
            }
        }
        return .{ .check_engines = .{
            .json = json,
            .timeout_ms = timeout_ms,
            .proxy = proxy,
            .github_token = github_token,
            .marginalia_api_key = marginalia_api_key,
            .state_dir = state_dir,
        } };
    }

    const start_idx: usize = if (std.mem.eql(u8, first, "search")) 1 else if (std.mem.startsWith(u8, first, "-")) return error.UnknownCommand else 0;

    var req: types.SearchRequest = .{
        .query = "",
        .proxy = default_proxy,
        .github_token = github_token,
        .marginalia_api_key = marginalia_api_key,
        .state_dir = default_state_dir,
    };

    var query_parts: std.ArrayList([]const u8) = .empty;
    defer query_parts.deinit(allocator);
    var engines_list: std.ArrayList(types.EngineId) = .empty;
    var inc_domains: std.ArrayList([]const u8) = .empty;
    var exc_domains: std.ArrayList([]const u8) = .empty;

    var i: usize = start_idx;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return .help;
        } else if (std.mem.eql(u8, a, "--json")) {
            req.format = .json;
        } else if (std.mem.eql(u8, a, "--jsonl")) {
            req.format = .jsonl;
        } else if (std.mem.eql(u8, a, "--urls-only")) {
            req.format = .urls;
        } else if (std.mem.eql(u8, a, "--text")) {
            req.format = .text;
        } else if (std.mem.eql(u8, a, "--explain")) {
            req.explain = true;
        } else if (std.mem.eql(u8, a, "--no-cache")) {
            req.no_cache = true;
        } else if (std.mem.eql(u8, a, "--no-second-query")) {
            req.second_query = false;
        } else if (std.mem.eql(u8, a, "--format")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.format = types.OutputFormat.fromStr(args[i]) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--max-results") or std.mem.eql(u8, a, "-n")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.max_results = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--max-per-domain")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.max_per_domain = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--max-chars")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.max_chars = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--lang") or std.mem.eql(u8, a, "--language")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.language = args[i];
        } else if (std.mem.eql(u8, a, "--freshness") or std.mem.eql(u8, a, "--time-range")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.time_range = types.TimeRange.fromStr(args[i]) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--timeout-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.timeout_ms = std.fmt.parseInt(u31, args[i], 10) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, a, "--proxy")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.proxy = args[i];
        } else if (std.mem.eql(u8, a, "--state-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            req.state_dir = args[i];
        } else if (std.mem.eql(u8, a, "--engines")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |tok| {
                const t = std.mem.trim(u8, tok, " ");
                if (t.len == 0) continue;
                const eid = types.EngineId.fromName(t) orelse return error.InvalidValue;
                try engines_list.append(allocator, eid);
            }
        } else if (std.mem.eql(u8, a, "--include-domains")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            try appendCsv(allocator, &inc_domains, args[i]);
        } else if (std.mem.eql(u8, a, "--exclude-domains")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            try appendCsv(allocator, &exc_domains, args[i]);
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.UnknownOption;
        } else {
            try query_parts.append(allocator, a);
        }
    }

    if (query_parts.items.len == 0) return error.MissingQuery;
    req.query = try std.mem.join(allocator, " ", query_parts.items);
    req.engines = try engines_list.toOwnedSlice(allocator);
    req.include_domains = try inc_domains.toOwnedSlice(allocator);
    req.exclude_domains = try exc_domains.toOwnedSlice(allocator);
    return .{ .search = req };
}

fn appendCsv(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), csv: []const u8) !void {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |tok| {
        const t = std.mem.trim(u8, tok, " ");
        if (t.len > 0) try list.append(allocator, t);
    }
}

test "parses search flags and joins multi-word query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][]const u8{
        "search",
        "確定申告",
        "医療費控除",
        "--urls-only",
        "--max-results",
        "5",
        "--max-chars",
        "2000",
        "--engines",
        "yahoo_jp,brave",
        "--no-cache",
    };
    const cmd = try parse(arena.allocator(), &argv, null, null, null, null);
    try std.testing.expect(cmd == .search);
    const req = cmd.search;
    try std.testing.expectEqualStrings("確定申告 医療費控除", req.query);
    try std.testing.expectEqual(types.OutputFormat.urls, req.format);
    try std.testing.expectEqual(@as(usize, 5), req.max_results);
    try std.testing.expectEqual(@as(usize, 2000), req.max_chars);
    try std.testing.expectEqual(@as(usize, 2), req.engines.len);
    try std.testing.expect(req.no_cache);

    const mcp_argv = [_][]const u8{"mcp"};
    const mcp_cmd = try parse(arena.allocator(), &mcp_argv, null, null, null, null);
    try std.testing.expect(mcp_cmd == .mcp);
}

test "parses serve flags the RustXNG launcher passes" {
    const t = std.testing;
    const cmd = try parse(t.allocator, &.{ "serve", "--bind", "::1", "--port", "19200", "--profile", "full", "--state-dir", "/tmp/s" }, null, null, "http://p", null);
    try t.expectEqualStrings("::1", cmd.serve.bind);
    try t.expectEqual(@as(u16, 19200), cmd.serve.port);
    try t.expectEqualStrings("http://p", cmd.serve.proxy.?);
    try t.expectEqualStrings("/tmp/s", cmd.serve.state_dir.?);
    try t.expectError(error.InvalidValue, parse(t.allocator, &.{ "serve", "--port", "70000" }, null, null, null, null));
    try t.expectError(error.MissingValue, parse(t.allocator, &.{ "serve", "--profile" }, null, null, null, null));
}
