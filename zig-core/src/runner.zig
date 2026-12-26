//! Parallel engine runner with SQLite circuit breaker, per-engine rate spacing,
//! short-lived query cache, typed failures, and in-query fallback.

const std = @import("std");
const types = @import("types.zig");
const router = @import("router.zig");
const rank = @import("rank.zig");
const guard = @import("guard.zig");
const query_expand = @import("query_expand.zig");
const engines = @import("engines/engines.zig");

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

fn cloneOutcomeCompact(alloc: std.mem.Allocator, res: types.EngineOutcome) !types.EngineOutcome {
    return switch (res) {
        .ok => |ok| blk: {
            const items = try alloc.alloc(types.RawResult, ok.results.len);
            for (ok.results, 0..) |r, idx| {
                items[idx] = .{
                    .url = try alloc.dupe(u8, r.url),
                    .title = try alloc.dupe(u8, r.title),
                    .content = try alloc.dupe(u8, r.content),
                    .engine = r.engine,
                    .position = r.position,
                    .published_date = if (r.published_date) |pd| try alloc.dupe(u8, pd) else null,
                };
            }
            const cookies = try alloc.alloc([]const u8, ok.set_cookies.len);
            for (ok.set_cookies, 0..) |sc, idx| {
                cookies[idx] = try alloc.dupe(u8, sc);
            }
            const tok: ?[]const u8 = if (ok.session_token) |t| try alloc.dupe(u8, t) else null;
            break :blk .{ .ok = .{
                .results = items,
                .elapsed_ms = ok.elapsed_ms,
                .set_cookies = cookies,
                .session_token = tok,
            } };
        },
        .err => |f| .{ .err = .{
            .engine = f.engine,
            .kind = f.kind,
            .detail = try alloc.dupe(u8, f.detail),
            .http_status = f.http_status,
            .elapsed_ms = f.elapsed_ms,
            .retry_after_sec = f.retry_after_sec,
        } },
    };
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

const WorkerSlot = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    guard_db: ?*guard.GuardDb,
    engine: types.EngineId,
    req: types.SearchRequest,
    is_japanese: bool,
    arena_owner: ?std.heap.ArenaAllocator = null,
    outcome: types.EngineOutcome = .{ .err = .{ .engine = .wikipedia, .kind = .network, .detail = "not run" } },

    /// How long the search may be held up by the spacing of one engine.
    fn maxWaitMs(self: *const WorkerSlot) u64 {
        if (self.req.engines.len > 0) return 60_000; // Asked for by name, so wait for it.
        // The only general web engine that Japanese searches ask first. Agents often search four at a time.
        if (self.engine == .yahoo_jp) return 3_000;
        return 1_200;
    }

    fn run(self: *WorkerSlot) void {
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
                    .wait_ms => |w| std.Io.sleep(self.io, .fromMilliseconds(@intCast(w)), .awake) catch {},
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
        var cookie_lease: ?guard.CookieLease = null;
        defer if (cookie_lease) |*cl| cl.deinit(self.allocator);
        var token_lease: ?guard.CookieLease = null;
        defer if (token_lease) |*tl| tl.deinit(self.allocator);
        if (!is_local) {
            if (self.guard_db) |db| {
                cookie_lease = db.getCookieHeader(self.allocator, self.engine, t0.sec);
                if (cookie_lease) |cl| req_local.cookie_header = cl.header;
                token_lease = db.getSessionToken(self.allocator, self.engine, t0.sec);
                if (token_lease) |tl| req_local.session_token = tl.header;
            }
        }

        // Execute HTTP fetch + HTML/JSON parsing in a scratch arena that frees immediately
        // once compact RawResults are copied out, preventing multi-MB peak RSS buildup across threads.
        const res = blk: {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const raw_res = engines.runEngine(scratch.allocator(), self.engine, req_local, self.is_japanese) catch |err|
                types.EngineOutcome{ .err = .{ .engine = self.engine, .kind = .network, .detail = @errorName(err) } };
            break :blk cloneOutcomeCompact(alloc, raw_res) catch
                types.EngineOutcome{ .err = .{ .engine = self.engine, .kind = .network, .detail = "OutOfMemory" } };
        };

        if (!is_local) {
            if (self.guard_db) |db| {
                const t1 = nowWall(self.io);
                const retry_after: i64 = switch (res) {
                    .err => |f| f.retry_after_sec,
                    .ok => 0,
                };
                db.recordOutcome(self.engine, res, t1.sec, t1.ms, retry_after);
                if (res == .ok) {
                    if (res.ok.set_cookies.len > 0) {
                        db.updateCookies(self.allocator, self.engine, res.ok.set_cookies, t1.sec, guard.default_cookie_ttl_secs);
                    }
                    if (res.ok.session_token) |tok| {
                        if (tok.len > 0) {
                            db.putSessionToken(self.engine, tok, t1.sec, guard.default_token_ttl_secs);
                        }
                    }
                    if (cache_key) |ck| {
                        db.putCachedResults(self.allocator, ck, res.ok.results, t1.sec, guard.default_cache_ttl_secs);
                    }
                }
            }
        }

        self.outcome = keepRecent(alloc, res, self.engine, self.req.time_range, t0.sec);
        self.arena_owner = arena;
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

    // Build primary batch + optional classical sub-query fan-out tasks running concurrently
    // on fast, keyless engines (zero rate-limit risk and ~0ms wall-clock overhead).
    var primary_tasks: [24]BatchTask = undefined;
    var primary_count: usize = 0;
    for (rp.primary()) |eng| {
        if (primary_count >= primary_tasks.len) break;
        primary_tasks[primary_count] = .{
            .engine = eng,
            .req = if (eng.takesSiteOperator()) site_req else req,
            .is_japanese = rp.is_japanese,
            .position_offset = 0,
            .is_fanout = false,
        };
        primary_count += 1;
    }

    if (req.fanout and req.engines.len == 0) {
        const fan = try query_expand.expand(arena, req.query);
        const fan_engines = fanoutEnginesFor(rp.category, rp.is_japanese);
        for (fan.slice()) |sub_q| {
            var sub_req = req;
            sub_req.query = sub_q;
            const sub_is_ja = router.containsJapanese(sub_q);
            for (fan_engines) |eng| {
                if (req.time_range != .any and eng.freshness() == .unsupported) continue;
                if (primary_count >= primary_tasks.len) break;
                primary_tasks[primary_count] = .{
                    .engine = eng,
                    .req = sub_req,
                    .is_japanese = sub_is_ja,
                    .position_offset = 1,
                    .is_fanout = true,
                };
                primary_count += 1;
            }
        }
    }

    try runTaskBatch(gpa, io, guard_ptr, arena, primary_tasks[0..primary_count], &raw_all, &ok_list, &fail_list);

    var rank_out = try rank.rankResults(gpa, raw_all.items, req, rp.category);
    errdefer rank_out.deinit();

    // In-query fallback: trigger when post-dedup/post-domain-cap ranked results fall short
    // of min(max_results, 6) (avoids serial fallback latency when primary already yielded 6+ strong results).
    const fallback_threshold = @min(req.max_results, 6);
    if (rank_out.items.len < fallback_threshold and rp.fallback().len > 0) {
        var fb_tasks: [16]BatchTask = undefined;
        var fb_count: usize = 0;
        for (rp.fallback()) |eng| {
            if (fb_count >= fb_tasks.len) break;
            fb_tasks[fb_count] = .{
                .engine = eng,
                .req = if (eng.takesSiteOperator()) site_req else req,
                .is_japanese = rp.is_japanese,
                .position_offset = 0,
                .is_fanout = false,
            };
            fb_count += 1;
        }
        try runTaskBatch(gpa, io, guard_ptr, arena, fb_tasks[0..fb_count], &raw_all, &ok_list, &fail_list);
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

const BatchTask = struct {
    engine: types.EngineId,
    req: types.SearchRequest,
    is_japanese: bool,
    position_offset: usize = 0,
    is_fanout: bool = false,
};

fn fanoutEnginesFor(category: types.QueryCategory, is_japanese: bool) []const types.EngineId {
    return switch (category) {
        .tech => if (is_japanese)
            &.{ .doc_catalog, .mdn, .stackexchange }
        else
            &.{ .doc_catalog, .mwmbl },
        .academic => &.{ .arxiv, .openalex },
        .en_general, .ja_general => &.{ .mwmbl, .doc_catalog },
        .domain_scoped => &.{},
    };
}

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
    raw_all: *std.ArrayList(types.RawResult),
    ok_list: *std.ArrayList(types.EngineId),
    fail_list: *std.ArrayList(types.EngineFailure),
) !void {
    if (tasks.len == 0) return;

    var slots: [24]WorkerSlot = undefined;
    var threads: [24]?std.Thread = @splat(null);
    const count = @min(tasks.len, slots.len);

    for (0..count) |i| {
        slots[i] = .{
            .allocator = gpa,
            .io = io,
            .guard_db = guard_db,
            .engine = tasks[i].engine,
            .req = tasks[i].req,
            .is_japanese = tasks[i].is_japanese,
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
                        .position = r.position + task.position_offset,
                        .published_date = if (r.published_date) |p| try arena.dupe(u8, p) else null,
                    });
                }
            },
            .err => |f| {
                if (!task.is_fanout) {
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

test {
    _ = query_expand;
}
