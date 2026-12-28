//! Parallel engine runner with SQLite circuit breaker, per-engine rate spacing,
//! short-lived query cache, typed failures, and in-query fallback.

const std = @import("std");
const types = @import("types.zig");
const router = @import("router.zig");
const rank = @import("rank.zig");
const guard = @import("guard.zig");
const http = @import("http_client.zig");
const engines = @import("engines/engines.zig");
const dates = @import("dates.zig");
const text = @import("text.zig");

fn nowWall(io: std.Io) struct { sec: i64, ms: i64 } {
    const ts = std.Io.Clock.real.now(io);
    return .{
        .sec = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s)),
        .ms = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms)),
    };
}

fn effectiveTimeoutMs(engine: types.EngineId, requested_ms: u31) u31 {
    // Respect explicit long user overrides (> 6s); tighten default per-engine tail caps.
    if (requested_ms > 6_000) return requested_ms;
    const cap: u31 = switch (engine) {
        .doc_catalog => 500,
        .mdn, .zenn, .qiita, .wikipedia, .stackexchange, .hackernews, .mwmbl, .github, .egov_laws => 2_500,
        .arxiv, .openalex, .europepmc, .dblp, .yahoo_jp, .brave, .startpage, .google_news, .ddg, .bing, .mojeek, .marginalia, .google => 3_800,
    };
    return @min(requested_ms, cap);
}

/// Copies the outcome out of the scratch memory of the engine. Dates become ISO dates here, and the date
/// that search pages put in front of a snippet moves to where it belongs.
fn cloneOutcomeCompact(alloc: std.mem.Allocator, res: types.EngineOutcome, now_sec: i64) !types.EngineOutcome {
    return switch (res) {
        .ok => |ok| blk: {
            const items = try alloc.alloc(types.RawResult, ok.results.len);
            for (ok.results, 0..) |r, idx| {
                const leading = dates.takeLeading(r.content, now_sec);
                const date = if (r.published_date) |pd|
                    try dates.normalize(alloc, pd, now_sec)
                else if (leading) |found|
                    try dates.format(alloc, found.date)
                else
                    null;
                items[idx] = .{
                    .url = try text.toUtf8(alloc, r.url),
                    .title = try text.toUtf8(alloc, r.title),
                    .content = try text.toUtf8(alloc, if (leading) |found| found.rest else r.content),
                    .engine = r.engine,
                    .position = r.position,
                    .published_date = if (date) |d| try alloc.dupe(u8, d) else null,
                    .host = try alloc.dupe(u8, r.host),
                };
            }
            break :blk .{ .ok = .{
                .results = items,
                .elapsed_ms = ok.elapsed_ms,
                .set_cookies = try dupeStrings(alloc, ok.set_cookies),
                .session_token = if (ok.session_token) |token| try alloc.dupe(u8, token) else null,
            } };
        },
        .err => |f| .{ .err = .{
            .engine = f.engine,
            .kind = f.kind,
            .detail = try alloc.dupe(u8, f.detail),
            .http_status = f.http_status,
            .elapsed_ms = f.elapsed_ms,
            .retry_after_sec = f.retry_after_sec,
            .set_cookies = try dupeStrings(alloc, f.set_cookies),
            .session_token = if (f.session_token) |token| try alloc.dupe(u8, token) else null,
        } },
    };
}

fn dupeStrings(alloc: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, strings.len);
    for (strings, out) |string, *copy| copy.* = try alloc.dupe(u8, string);
    return out;
}

/// Adds `site:` for the wanted domains, so engines search inside them instead of losing their results to
/// the filter in rank.zig. A query that has its own `site:` stays as it is.
fn withSites(arena: std.mem.Allocator, query: []const u8, domains: []const []const u8) ![]const u8 {
    const max_sites = 6; // Longer OR lists get cut or refused by the engines.
    if (domains.len == 0 or domains.len > max_sites or router.hasSiteOperator(query)) return query;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("{s} ", .{query}) catch return error.OutOfMemory;
    if (domains.len > 1) w.writeByte('(') catch return error.OutOfMemory;
    for (domains, 0..) |domain, i| {
        w.print("{s}site:{s}", .{ if (i > 0) " OR " else "", domain }) catch return error.OutOfMemory;
    }
    if (domains.len > 1) w.writeByte(')') catch return error.OutOfMemory;
    return out.written();
}

test "wanted domains become site operators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("zig", try withSites(a, "zig", &.{}));
    try eq("zig site:ziglang.org", try withSites(a, "zig", &.{"ziglang.org"}));
    try eq("zig (site:a.jp OR site:b.jp)", try withSites(a, "zig", &.{ "a.jp", "b.jp" }));
    try eq("zig site:x.jp", try withSites(a, "zig site:x.jp", &.{"a.jp"}));
}

test "results without a recent date are dropped, and none left is a typed failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const now: i64 = 1_798_329_600; // 2026-12-27
    const r: types.RawResult = .{ .url = "u", .title = "t", .content = "", .engine = .arxiv, .position = 1 };
    var fresh = r;
    fresh.published_date = "2026-12-26T00:00:00Z";
    var old = r;
    old.published_date = "2020-01-01";
    const mixed = keepRecent(arena.allocator(), .{ .ok = .{ .results = &.{ old, r, fresh }, .elapsed_ms = 1 } }, .arxiv, .week, now);
    try std.testing.expectEqual(@as(usize, 1), mixed.ok.results.len);
    const none = keepRecent(arena.allocator(), .{ .ok = .{ .results = &.{old}, .elapsed_ms = 1 } }, .arxiv, .week, now);
    try std.testing.expectEqual(types.EngineErrorKind.empty, none.err.kind);
}

/// Drops results outside the freshness window for engines that date their results but do not filter.
fn keepRecent(arena: std.mem.Allocator, outcome: types.EngineOutcome, engine: types.EngineId, range: types.TimeRange, now_sec: i64) types.EngineOutcome {
    if (range == .any or outcome != .ok or engine.freshness() != .by_date) return outcome;
    var kept: std.ArrayList(types.RawResult) = .empty;
    for (outcome.ok.results) |r| {
        if (range.contains(r.published_date orelse "", now_sec)) kept.append(arena, r) catch break;
    }
    if (kept.items.len == 0) return .{ .err = .{
        .engine = engine,
        .kind = .empty,
        .detail = "no result inside the freshness window",
        .http_status = 200,
        .elapsed_ms = outcome.ok.elapsed_ms,
    } };
    var ok = outcome.ok;
    ok.results = kept.items;
    return .{ .ok = ok };
}

/// The engines that are asked at the same time.
const Batch = struct {
    started_ms: i64,
    /// Null when the caller named the engines: then every one of them is waited for.
    enough_results: ?usize,
    /// Slow engines get at least this long, even if another one has answered well.
    at_least_ms: i64,
    deadline: types.Deadline = .{},

    /// A search does not wait long for the rest once a general web engine has answered well.
    const grace_ms = 250;

    fn answered(self: *Batch, engine: types.EngineId, outcome: types.EngineOutcome) void {
        const enough = self.enough_results orelse return;
        if (outcome != .ok or outcome.ok.results.len < enough) return;
        if (!engine.searchesWeb()) return;
        self.deadline.bringForward(@max(types.Deadline.nowMs() + grace_ms, self.started_ms + self.at_least_ms));
    }
};

/// How long a search may be held up by the spacing of an engine that it can do without.
const max_spacing_ms = 600;

/// Less time than this is not enough for a second request.
const min_retry_ms = 300;

fn wasBlocked(outcome: types.EngineOutcome) bool {
    return outcome == .err and outcome.err.kind == .blocked;
}

fn wasRefused(outcome: types.EngineOutcome) bool {
    return outcome == .err and (outcome.err.kind == .blocked or outcome.err.kind == .rate_limited);
}

const WorkerSlot = struct {
    allocator: std.mem.Allocator,
    batch: *Batch,
    io: std.Io,
    guard_db: ?*guard.GuardDb,
    engine: types.EngineId,
    req: types.SearchRequest,
    is_japanese: bool,
    is_second_query: bool,
    arena_owner: ?std.heap.ArenaAllocator = null,
    outcome: types.EngineOutcome = .{ .err = .{ .engine = .wikipedia, .kind = .network, .detail = "not run" } },

    /// How long the search may be held up by the spacing of one engine.
    fn maxWaitMs(self: *const WorkerSlot) u64 {
        if (self.req.engines.len > 0) return 60_000; // Asked for by name, so wait for it.
        // The general web engine that every search asks first. Agents often search four at a time.
        if (self.engine == .yahoo_jp and !self.is_second_query) return 3_000;
        return max_spacing_ms;
    }

    /// False when the search ended first.
    fn waitForTurn(self: *WorkerSlot, wait_ms: u64) bool {
        const until = types.Deadline.nowMs() + @as(i64, @intCast(wait_ms));
        while (true) {
            const left = until - types.Deadline.nowMs();
            if (self.batch.deadline.leftMs() <= 0) return false;
            if (left <= 0) return true;
            std.Io.sleep(self.io, .fromMilliseconds(@min(left, 25)), .awake) catch return false;
        }
    }

    fn run(self: *WorkerSlot) void {
        self.ask();
        if (!self.is_second_query) self.batch.answered(self.engine, self.outcome);
    }

    fn ask(self: *WorkerSlot) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        const alloc = arena.allocator();
        const t0 = nowWall(self.io);

        if (self.req.time_range != .any and self.engine.freshness() == .unsupported) {
            self.outcome = .{ .err = .{ .engine = self.engine, .kind = .unsupported, .detail = "cannot filter by freshness" } };
            self.arena_owner = arena;
            return;
        }

        const is_local = self.engine == .doc_catalog;
        var cache_key: ?[]u8 = null;
        if (!is_local) {
            if (self.guard_db) |db| {
                cache_key = guard.GuardDb.buildCacheKey(alloc, self.engine, self.req, self.is_japanese) catch null;
                if (!self.req.no_cache) {
                    if (cache_key) |ck| {
                        if (db.getCachedResults(alloc, self.engine, ck, t0.sec)) |hit| {
                            self.outcome = keepRecent(alloc, .{ .ok = .{ .results = hit, .elapsed_ms = 0 } }, self.engine, self.req.time_range, t0.sec);
                            self.arena_owner = arena;
                            return;
                        }
                    }
                }

                switch (db.reserve(self.engine, t0.sec, t0.ms, self.maxWaitMs())) {
                    .proceed => {},
                    .wait_ms => |w| {
                        const stopped = !self.waitForTurn(w);
                        // Another search may have been refused in the meantime.
                        if (stopped or db.isResting(self.engine, nowWall(self.io).sec)) {
                            self.outcome = .{ .err = if (stopped)
                                .{ .engine = self.engine, .kind = .timeout, .detail = engines.stopped_detail }
                            else
                                .{ .engine = self.engine, .kind = .cooldown, .detail = "refused another search during the wait" } };
                            self.arena_owner = arena;
                            return;
                        }
                    },
                    .skip_spacing => |w| {
                        const detail = std.fmt.allocPrint(alloc, "polite spacing skip ({d}ms wait)", .{w}) catch "polite spacing skip";
                        self.outcome = .{ .err = .{
                            .engine = self.engine,
                            .kind = .cooldown,
                            .detail = detail,
                        } };
                        self.arena_owner = arena;
                        return;
                    },
                    .skip_cooldown => |cd| {
                        const detail = std.fmt.allocPrint(alloc, "cooldown active ({d}s remaining, blocks={d})", .{ cd.remaining_sec, cd.consecutive_blocks }) catch "cooldown active";
                        self.outcome = .{ .err = .{
                            .engine = self.engine,
                            .kind = .cooldown,
                            .detail = detail,
                        } };
                        self.arena_owner = arena;
                        return;
                    },
                }
            }
        }

        var req_local = self.req;
        req_local.timeout_ms = effectiveTimeoutMs(self.engine, self.req.timeout_ms);
        req_local.deadline = &self.batch.deadline;
        if (self.guard_db) |db| if (self.engine.servesBrowsers()) {
            req_local.identity = db.identityFor(self.engine);
        };
        var res = self.request(alloc, req_local, t0.sec);
        // 429 は回線の混み具合なので、名乗りも Cookie も替えない。替えるのは遮断されたときだけ。
        if (self.guard_db) |db| if (self.engine.servesBrowsers() and wasBlocked(res)) {
            // The site did not like the browser. Ask once more as another one, with a new connection and without the
            // old cookies.
            db.forgetSession(self.engine);
            req_local.identity = db.changeIdentity(self.engine, req_local.identity);
            if (self.batch.deadline.leftMs() > min_retry_ms) {
                db.countRequest(self.engine, nowWall(self.io).ms);
                const second = self.request(alloc, req_local, t0.sec);
                // 2 回目が 429 なら、名乗りは替えない。替えると次の検索が 3 つ目の身元から始まる。
                if (wasBlocked(second)) _ = db.changeIdentity(self.engine, req_local.identity);
                // A network error says less about the engine than the refusal before it.
                if (second == .ok or wasRefused(second) or second.err.kind == .empty) res = second;
            }
        };

        if (!is_local) {
            if (self.guard_db) |db| {
                const t1 = nowWall(self.io);
                const retry_after: i64 = switch (res) {
                    .err => |f| f.retry_after_sec,
                    .ok => 0,
                };
                db.recordOutcome(self.engine, res, t1.sec, t1.ms, retry_after);
                db.keepSession(self.allocator, self.engine, res, t1.sec);
                if (res == .ok) {
                    if (cache_key) |ck| {
                        db.putCachedResults(self.allocator, ck, res.ok.results, t1.sec, guard.default_cache_ttl_secs);
                    }
                }
            }
        }

        self.outcome = keepRecent(alloc, res, self.engine, self.req.time_range, t0.sec);
        self.arena_owner = arena;
    }

    /// Asks the engine once, with the cookies and the token of its session.
    fn request(self: *WorkerSlot, alloc: std.mem.Allocator, req: types.SearchRequest, now_sec: i64) types.EngineOutcome {
        var req_local = req;
        var cookie_lease: ?guard.CookieLease = null;
        defer if (cookie_lease) |*cl| cl.deinit(self.allocator);
        var token_lease: ?guard.CookieLease = null;
        defer if (token_lease) |*tl| tl.deinit(self.allocator);
        if (self.engine != .doc_catalog) if (self.guard_db) |db| {
            cookie_lease = db.getCookieHeader(self.allocator, self.engine, now_sec);
            if (cookie_lease) |cl| req_local.cookie_header = cl.header;
            token_lease = db.getSessionToken(self.allocator, self.engine, now_sec);
            if (token_lease) |tl| req_local.session_token = tl.header;
        };

        // The page is fetched and parsed in memory that is freed as soon as the results are copied out of it, so that
        // the engines do not all hold their pages at the same time.
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const outcome = engines.runEngine(scratch.allocator(), self.engine, req_local, self.is_japanese) catch |err|
            types.EngineOutcome{ .err = .{ .engine = self.engine, .kind = .network, .detail = @errorName(err) } };
        return cloneOutcomeCompact(alloc, outcome, now_sec) catch
            .{ .err = .{ .engine = self.engine, .kind = .network, .detail = "OutOfMemory" } };
    }

    fn deinit(self: *WorkerSlot) void {
        if (self.arena_owner) |*a| a.deinit();
    }
};

pub const RunResult = struct {
    response: types.SearchResponse,
    rank_out: rank.RankOutput,
    arena_owner: std.heap.ArenaAllocator,

    pub fn deinit(self: *RunResult) void {
        self.rank_out.deinit();
        self.arena_owner.deinit();
    }
};

pub fn executeSearch(
    gpa: std.mem.Allocator,
    io: std.Io,
    req: types.SearchRequest,
) !RunResult {
    var guard_db_opt = guard.openDefault(gpa, io, req.state_dir);
    defer if (guard_db_opt) |*db| db.close();
    const guard_ptr: ?*guard.GuardDb = if (guard_db_opt) |*db| db else null;
    return executeSearchWithGuard(gpa, io, req, guard_ptr);
}

pub fn executeSearchWithGuard(
    gpa: std.mem.Allocator,
    io: std.Io,
    req: types.SearchRequest,
    guard_ptr: ?*guard.GuardDb,
) !RunResult {
    const start_ts = std.Io.Clock.awake.now(io);
    const rp = router.plan(req);

    var arena_owner = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_owner.deinit();
    const arena = arena_owner.allocator();

    var raw_all: std.ArrayList(types.RawResult) = .empty;
    var ok_list: std.ArrayList(types.EngineId) = .empty;
    var fail_list: std.ArrayList(types.EngineFailure) = .empty;

    var site_req = req;
    site_req.query = try withSites(arena, req.query, req.include_domains);

    const now = nowWall(io);
    var tasks: std.ArrayList(BatchTask) = .empty;
    var web_resting = true;
    for (rp.primary()) |engine| {
        try tasks.append(arena, .{ .engine = engine, .req = if (engine.takesSiteOperator()) site_req else req, .is_japanese = rp.is_japanese });
        if (engine.searchesWeb() and !(guard_ptr != null and guard_ptr.?.isResting(engine, now.sec))) web_resting = false;
    }
    var fallback_tasks: std.ArrayList(BatchTask) = .empty;
    for (rp.fallback()) |engine| {
        try fallback_tasks.append(arena, .{ .engine = engine, .req = if (engine.takesSiteOperator()) site_req else req, .is_japanese = rp.is_japanese });
    }

    const brave_is_asked = containsEngine(rp.primary(), .brave) and
        (guard_ptr == null or guard_ptr.?.hasTurnWithin(.brave, now.sec, now.ms, max_spacing_ms));
    if (try router.secondQuery(arena, req, rp.category, brave_is_asked)) |query| if (guard_ptr == null or !guard_ptr.?.isBusy(.yahoo_jp, now.ms)) {
        var second_req = req;
        second_req.query = query;
        try tasks.append(arena, .{ .engine = .yahoo_jp, .req = second_req, .is_japanese = rp.is_japanese, .is_second_query = true });
    };

    // No point in waiting for the first engines when they are known to be resting.
    if (web_resting) {
        try tasks.appendSlice(arena, fallback_tasks.items);
        fallback_tasks.clearRetainingCapacity();
    }
    try runTaskBatch(gpa, io, guard_ptr, arena, tasks.items, if (web_resting) fallback_wait_ms else 900, &raw_all, &ok_list, &fail_list);

    var rank_out = try rank.rankResults(gpa, raw_all.items, req, rp.category);
    errdefer rank_out.deinit();

    // Small sites and indexes can fill the list on their own, but they are no substitute for a search of the whole web.
    const web_answered = for (ok_list.items) |engine| {
        if (engine.searchesWeb()) break true;
    } else false;
    if ((!web_answered or rank_out.items.len < @min(req.max_results, 6)) and fallback_tasks.items.len > 0) {
        try runTaskBatch(gpa, io, guard_ptr, arena, fallback_tasks.items, fallback_wait_ms, &raw_all, &ok_list, &fail_list);
        rank_out.deinit();
        rank_out = try rank.rankResults(gpa, raw_all.items, req, rp.category);
    }

    if (findDestinations(gpa, io, guard_ptr, arena, req, rank_out.items, raw_all.items)) {
        rank_out.deinit();
        rank_out = try rank.rankResults(gpa, raw_all.items, req, rp.category);
    }

    const end_ts = std.Io.Clock.awake.now(io);
    const elapsed_ns = end_ts.nanoseconds - start_ts.nanoseconds;
    const elapsed_ms: u64 = @intCast(@max(@divTrunc(elapsed_ns, std.time.ns_per_ms), 0));

    return .{
        .response = .{
            .query = req.query,
            .category = rp.category,
            .elapsed_ms = elapsed_ms,
            .results = rank_out.items,
            .engines_ok = try ok_list.toOwnedSlice(arena),
            .failures = try fail_list.toOwnedSlice(arena),
        },
        .rank_out = rank_out,
        .arena_owner = arena_owner,
    };
}

/// Reading where the links of Brave lead: one after the other over one connection, as a person would open them.
const relay_limit = 8;
const relay_budget_ms = 1_200;
const relay_pause_ms = 30;
const relay_ttl_secs = 24 * 60 * 60;

/// Brave often links to a page of its own. For the results that made it into the answer, this reads where
/// they lead and corrects `raw_all`. False when nothing changed.
fn findDestinations(
    gpa: std.mem.Allocator,
    io: std.Io,
    guard_ptr: ?*guard.GuardDb,
    arena: std.mem.Allocator,
    req: types.SearchRequest,
    ranked: []const types.RankedResult,
    raw_all: []types.RawResult,
) bool {
    const now = nowWall(io);
    var unknown: [relay_limit]struct { engine: types.EngineId, relay: []const u8, key: ?[]const u8 } = undefined;
    var count: usize = 0;
    var changed = false;
    for (ranked) |result| {
        const engine = engines.relay.engineOf(result.url) orelse continue;
        const key = destinationKey(arena, raw_all, result.url);
        if (key) |k| if (guard_ptr) |db| if (db.getCachedResults(arena, engine, k, now.sec)) |hit| {
            setDestination(raw_all, result.url, hit[0].url);
            changed = true;
            continue;
        };
        if (count == unknown.len or (guard_ptr != null and guard_ptr.?.isResting(engine, now.sec))) continue;
        unknown[count] = .{ .engine = engine, .relay = result.url, .key = key };
        count += 1;
    }

    var deadline: types.Deadline = .{};
    deadline.bringForward(types.Deadline.nowMs() + relay_budget_ms);
    var stopped: std.EnumSet(types.EngineId) = .empty;
    for (unknown[0..count], 0..) |item, i| {
        if (stopped.contains(item.engine)) continue;
        if (i > 0) std.Io.sleep(io, .fromMilliseconds(relay_pause_ms), .awake) catch break;
        if (deadline.leftMs() <= 0) break;
        const identity: types.Identity = if (guard_ptr) |db| db.identityFor(item.engine) else .chrome;
        const url = switch (engines.relay.destination(arena, item.relay, .{ .timeout_ms = 900, .deadline = &deadline, .proxy = req.proxy, .identity = identity })) {
            .found => |url| url,
            .unknown => continue,
            .failed => {
                stopped.insert(item.engine);
                continue;
            },
            .refused => |failure| {
                const at = nowWall(io);
                if (guard_ptr) |db| db.recordOutcome(item.engine, .{ .err = failure }, at.sec, at.ms, failure.retry_after_sec);
                stopped.insert(item.engine);
                continue;
            },
        };
        setDestination(raw_all, item.relay, url);
        changed = true;
        if (item.key) |k| if (guard_ptr) |db| {
            const entry: types.RawResult = .{ .url = url, .title = "", .content = "", .engine = item.engine, .position = 1 };
            db.putCachedResults(gpa, k, &.{entry}, now.sec, relay_ttl_secs);
        };
    }
    return changed;
}

/// The same page gets another relay link in every search, but keeps its host and its title. Null when two links of
/// this answer share both, because then they do not tell the pages apart.
fn destinationKey(arena: std.mem.Allocator, raw_all: []const types.RawResult, relay: []const u8) ?[]const u8 {
    const raw = for (raw_all) |raw| {
        if (std.mem.eql(u8, raw.url, relay)) break raw;
    } else return null;
    for (raw_all) |other| {
        if (engines.relay.engineOf(other.url) == raw.engine and !std.mem.eql(u8, other.url, relay) and
            std.mem.eql(u8, other.host, raw.host) and std.mem.eql(u8, other.title, raw.title)) return null;
    }
    return std.fmt.allocPrint(arena, "{s}-destination|{s}|{s}", .{ raw.engine.name(), raw.host, raw.title }) catch null;
}

fn setDestination(raw_all: []types.RawResult, relay: []const u8, url: []const u8) void {
    for (raw_all) |*raw| {
        if (!std.mem.eql(u8, raw.url, relay)) continue;
        raw.url = url;
        raw.host = "";
    }
}

test "a known destination is used while Brave rests, and look-alikes are not mixed up" {
    const t = std.testing;
    var arena_owner: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();
    var db = try guard.GuardDb.openInMemory();
    defer db.close();
    const now = nowWall(t.io);
    const link = "https://search.brave.com/go/v1/";
    const zig: types.RawResult = .{ .url = link ++ "old", .host = "ziglang.org", .title = "Zig", .content = "", .engine = .brave, .position = 1 };

    // Yesterday's search found it behind another link. Since then Brave has refused us.
    const key = destinationKey(arena, &.{zig}, zig.url).?;
    db.putCachedResults(t.allocator, key, &.{.{ .url = "https://ziglang.org/", .title = "", .content = "", .engine = .brave, .position = 1 }}, now.sec, 60);
    db.recordOutcome(.brave, .{ .err = .{ .engine = .brave, .kind = .rate_limited, .detail = "HTTP 429" } }, now.sec, now.ms, 0);

    var raws = [_]types.RawResult{ zig, zig, zig };
    raws[0].url = link ++ "new";
    raws[1] = .{ .url = link ++ "a", .host = "example.org", .title = "Home", .content = "", .engine = .brave, .position = 2 };
    raws[2] = .{ .url = link ++ "b", .host = "example.org", .title = "Home", .content = "", .engine = .brave, .position = 3 };
    try t.expectEqual(null, destinationKey(arena, &raws, raws[1].url));

    const req: types.SearchRequest = .{ .query = "zig" };
    var ranked = try rank.rankResults(t.allocator, &raws, req, .en_general);
    defer ranked.deinit();
    try t.expect(findDestinations(t.allocator, t.io, &db, arena, req, ranked.items, &raws));
    try t.expectEqualStrings("https://ziglang.org/", raws[0].url);
    try t.expectEqualStrings(link ++ "a", raws[1].url);
}

/// Startpage leads the fallback engines and needs about 1.25 seconds.
const fallback_wait_ms = 1_400;

const BatchTask = struct {
    engine: types.EngineId,
    req: types.SearchRequest,
    is_japanese: bool,
    is_second_query: bool = false,
};

fn containsEngine(list: []const types.EngineId, target: types.EngineId) bool {
    for (list) |e| {
        if (e == target) return true;
    }
    return false;
}

fn runTaskBatch(
    gpa: std.mem.Allocator,
    io: std.Io,
    guard_db: ?*guard.GuardDb,
    arena: std.mem.Allocator,
    tasks: []const BatchTask,
    at_least_ms: i64,
    raw_all: *std.ArrayList(types.RawResult),
    ok_list: *std.ArrayList(types.EngineId),
    fail_list: *std.ArrayList(types.EngineFailure),
) !void {
    if (tasks.len == 0) return;

    const first = tasks[0].req;
    var batch: Batch = .{
        .started_ms = types.Deadline.nowMs(),
        .enough_results = if (first.engines.len > 0) null else @min(first.max_results, 6),
        .at_least_ms = at_least_ms,
    };
    var slots: [24]WorkerSlot = undefined;
    var threads: [24]?std.Thread = @splat(null);
    const count = @min(tasks.len, slots.len);

    for (0..count) |i| {
        slots[i] = .{
            .allocator = gpa,
            .batch = &batch,
            .io = io,
            .guard_db = guard_db,
            .engine = tasks[i].engine,
            .req = tasks[i].req,
            .is_japanese = tasks[i].is_japanese,
            .is_second_query = tasks[i].is_second_query,
        };
    }
    defer {
        for (0..count) |i| slots[i].deinit();
    }

    // Spawn workers for slots[1..count] and execute slots[0] inline on the calling thread
    // (zero thread-spawn overhead for single-engine calls, and 1 fewer OS thread/stack for batches).
    for (1..count) |i| {
        threads[i] = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, WorkerSlot.run, .{&slots[i]}) catch
            (std.Thread.spawn(.{}, WorkerSlot.run, .{&slots[i]}) catch null);
        if (threads[i] == null) {
            slots[i].run();
        }
    }
    slots[0].run();
    for (1..count) |i| {
        if (threads[i]) |th| th.join();
    }

    for (0..count) |i| {
        const task = tasks[i];
        switch (slots[i].outcome) {
            .ok => |ok| {
                if (!containsEngine(ok_list.items, slots[i].engine)) {
                    try ok_list.append(arena, slots[i].engine);
                }
                for (ok.results) |r| {
                    try raw_all.append(arena, .{
                        .url = try arena.dupe(u8, r.url),
                        .title = try arena.dupe(u8, r.title),
                        .content = try arena.dupe(u8, r.content),
                        .engine = r.engine,
                        .position = r.position,
                        .from_second_query = task.is_second_query,
                        .published_date = if (r.published_date) |p| try arena.dupe(u8, p) else null,
                        .host = try arena.dupe(u8, r.host),
                    });
                }
            },
            .err => |f| {
                if (!task.is_second_query) {
                    try fail_list.append(arena, .{
                        .engine = f.engine,
                        .kind = f.kind,
                        .detail = try arena.dupe(u8, f.detail),
                        .http_status = f.http_status,
                        .elapsed_ms = f.elapsed_ms,
                    });
                }
            },
        }
    }
}
