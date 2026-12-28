//! User-risk protection core (SQLite-backed):
//! 1. Persistent per-engine circuit breaker with exponential backoff on 429 / block / challenge.
//! 2. Per-engine minimum request spacing (rate limiter) to avoid burst-triggering IP blocks.
//! 3. Short-lived per-engine query result cache (10 min TTL) to avoid redundant upstream hits.
//!
//! Zero Chrome, zero retry-on-block: when an engine signals rate_limited or blocked,
//! ZigXNG stops hitting it immediately across processes until cooldown expires.

const std = @import("std");
const c = @import("shared/c_sqlite.zig");
const types = @import("types.zig");

pub const db_file_name = "state-v1.sqlite3";
pub const default_cache_ttl_secs: i64 = 10 * 60;
pub const default_cookie_ttl_secs: i64 = 30 * 60;
pub const default_token_ttl_secs: i64 = 15 * 60;

pub const WindowQuota = struct {
    max_requests: i64,
    window_ms: i64,
};

/// Rolling time-window request cap for engines with strict per-minute 429 walls.
/// Brave triggers HTTP 429 SPA challenges after 6 requests in 60s; capping at 5/60s keeps IP clean.
pub fn windowQuota(engine: types.EngineId) ?WindowQuota {
    return switch (engine) {
        .brave => .{ .max_requests = 5, .window_ms = 60_000 },
        .google => .{ .max_requests = 4, .window_ms = 60_000 },
        // Shows a CAPTCHA after five requests in half a minute. One request every 17 seconds is fine.
        .startpage => .{ .max_requests = 3, .window_ms = 60_000 },
        // Answered HTTP 429 after about 90 requests in six minutes.
        .yahoo_jp => .{ .max_requests = 60, .window_ms = 5 * 60_000 },
        // Qiita unauthenticated API v2 cap is 60 req/hr; cap at 45/hr to stay safely under limit.
        .qiita => .{ .max_requests = 45, .window_ms = 3_600_000 },
        else => null,
    };
}

/// Half of what `windowQuota` gives yahoo_jp in the same time. The rest is left for the first questions.
const busy_requests = 30;
const busy_window_ms = 5 * 60_000;

/// Sensitive Cookie lease — callers MUST call `deinit` to `secureZero` memory.
pub const CookieLease = struct {
    header: []u8,

    pub fn deinit(self: *CookieLease, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.header);
        allocator.free(self.header);
        self.* = undefined;
    }
};

extern "c" fn sqlite3_db_mutex(db: *c.Db) ?*anyopaque;
extern "c" fn sqlite3_mutex_enter(mutex: ?*anyopaque) void;
extern "c" fn sqlite3_mutex_leave(mutex: ?*anyopaque) void;

pub const Error = error{
    SqliteFailed,
    OutOfMemory,
};

pub const GuardDecision = union(enum) {
    /// The request is booked and may be sent now.
    proceed,
    /// The request is booked for this many milliseconds from now.
    wait_ms: u64,
    /// Not booked: the next free slot is further away than the caller wants to wait.
    skip_spacing: u64,
    skip_cooldown: struct {
        remaining_sec: i64,
        consecutive_blocks: i64,
    },
};

/// Minimum polite interval (ms) between consecutive requests to the same engine.
/// Protects the user's IP from burst rate-limits (especially Brave 429 & Google walls).
pub fn minIntervalMs(engine: types.EngineId) i64 {
    return switch (engine) {
        .google, .brave => 5_000,
        .mojeek, .marginalia, .google_news, .arxiv => 3_000,
        .startpage => 2_000,
        .ddg => 1_500,
        .mwmbl, .dblp => 1_100,
        .yahoo_jp => 200,
        .bing, .stackexchange, .openalex, .europepmc, .wikipedia, .qiita => 1_000,
        .hackernews, .github, .mdn, .egov_laws, .zenn => 500,
        .doc_catalog => 0,
    };
}

/// The interval after the request at `last_ms`, up to 30% above the minimum: requests at an exact beat look like a machine.
/// It depends only on the last request, so every process that looks at the same booking gets the same answer.
fn intervalAfter(engine: types.EngineId, last_ms: i64) i64 {
    const shortest = minIntervalMs(engine);
    const dice = std.hash.Wyhash.hash(@backingInt(engine), std.mem.asBytes(&last_ms)) % 31;
    return shortest + @divTrunc(shortest * @as(i64, @intCast(dice)), 100);
}

/// Pure exponential backoff calculation (seconds) for circuit breaker cooldown.
pub fn backoffSeconds(kind: types.EngineErrorKind, consecutive_blocks: i64, retry_after_sec: i64) i64 {
    if (retry_after_sec > 0) {
        return std.math.clamp(retry_after_sec, 30, 3600);
    }
    const n: u6 = @intCast(std.math.clamp(consecutive_blocks - 1, 0, 4));
    return switch (kind) {
        .rate_limited => @min(@as(i64, 60) << n, 1800),
        .blocked => @min(@as(i64, 180) << @min(n, 3), 3600),
        else => 0,
    };
}

const schema_sql: [:0]const u8 =
    \\PRAGMA busy_timeout = 5000;
    \\PRAGMA journal_mode = WAL;
    \\PRAGMA synchronous = NORMAL;
    \\PRAGMA cache_size = -512;
    \\PRAGMA temp_store = MEMORY;
    \\PRAGMA mmap_size = 0;
    \\CREATE TABLE IF NOT EXISTS engine_state (
    \\  engine TEXT PRIMARY KEY,
    \\  last_request_ms INTEGER NOT NULL DEFAULT 0,
    \\  cooldown_until_sec INTEGER NOT NULL DEFAULT 0,
    \\  consecutive_blocks INTEGER NOT NULL DEFAULT 0,
    \\  last_reason TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE IF NOT EXISTS query_cache (
    \\  cache_key TEXT PRIMARY KEY,
    \\  payload_json TEXT NOT NULL,
    \\  expires_at INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS engine_cookies (
    \\  engine TEXT PRIMARY KEY,
    \\  cookie_header TEXT NOT NULL,
    \\  expires_at INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS engine_hits (
    \\  engine TEXT NOT NULL,
    \\  ts_ms INTEGER NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_engine_hits_engine_ts ON engine_hits(engine, ts_ms);
    \\CREATE TABLE IF NOT EXISTS engine_identities (
    \\  engine TEXT PRIMARY KEY,
    \\  identity TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS engine_tokens (
    \\  engine TEXT PRIMARY KEY,
    \\  token TEXT NOT NULL,
    \\  expires_at INTEGER NOT NULL
    \\);
;

pub const GuardDb = struct {
    db: *c.Db,

    pub fn open(path_z: [:0]const u8) Error!GuardDb {
        var db_ptr: ?*c.Db = null;
        const flags = c.OPEN_READWRITE | c.OPEN_CREATE | c.OPEN_FULLMUTEX;
        if (c.sqlite3_open_v2(path_z.ptr, &db_ptr, flags, null) != c.OK or db_ptr == null) {
            if (db_ptr) |d| _ = c.sqlite3_close_v2(d);
            return error.SqliteFailed;
        }
        const db = db_ptr.?;
        if (c.sqlite3_exec(db, schema_sql.ptr, null, null, null) != c.OK) {
            _ = c.sqlite3_close_v2(db);
            return error.SqliteFailed;
        }
        return .{ .db = db };
    }

    pub fn openInMemory() Error!GuardDb {
        return open(":memory:");
    }

    pub fn close(self: *GuardDb) void {
        _ = c.sqlite3_close_v2(self.db);
        self.* = undefined;
    }

    /// Books the next slot of the engine before anything is sent. The time used to be recorded only after
    /// the answer, so searches running at the same time all saw a free engine and hit it together.
    /// The transaction covers other processes, the mutex covers threads that share this connection.
    pub fn reserve(self: *GuardDb, engine: types.EngineId, now_sec: i64, now_ms: i64, max_wait_ms: u64) GuardDecision {
        const mutex = sqlite3_db_mutex(self.db);
        sqlite3_mutex_enter(mutex);
        defer sqlite3_mutex_leave(mutex);
        const locked = c.sqlite3_exec(self.db, "BEGIN IMMEDIATE;", null, null, null) == c.OK;
        defer if (locked) {
            _ = c.sqlite3_exec(self.db, "COMMIT;", null, null, null);
        };

        const decision = self.checkBeforeRequest(engine, now_sec, now_ms);
        const wait: u64 = switch (decision) {
            .proceed => 0,
            .wait_ms => |w| if (w > max_wait_ms) return .{ .skip_spacing = w } else w,
            .skip_cooldown, .skip_spacing => return decision,
        };
        const slot_ms = now_ms + @as(i64, @intCast(wait));
        self.touchLastRequest(engine.name(), slot_ms);
        if (windowQuota(engine)) |q| self.recordHit(engine.name(), slot_ms, q.window_ms);
        return decision;
    }

    /// Whether a request to the engine could be sent this soon. Books nothing.
    pub fn hasTurnWithin(self: *GuardDb, engine: types.EngineId, now_sec: i64, now_ms: i64, max_wait_ms: u64) bool {
        return switch (self.checkBeforeRequest(engine, now_sec, now_ms)) {
            .proceed => true,
            .wait_ms => |w| w <= max_wait_ms,
            .skip_cooldown, .skip_spacing => false,
        };
    }

    /// Whether the engine has had so many requests lately that the optional ones should stay away from it.
    pub fn isBusy(self: *GuardDb, engine: types.EngineId, now_ms: i64) bool {
        const sql = "SELECT COUNT(*) FROM engine_hits WHERE engine = ?1 AND ts_ms > ?2;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return false;
        defer _ = c.sqlite3_finalize(stmt);
        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, now_ms - busy_window_ms);
        return c.sqlite3_step(stmt.?) == c.ROW and c.sqlite3_column_int64(stmt.?, 0) >= busy_requests;
    }

    /// The engine refused us lately, so nothing at all is sent to it.
    pub fn isResting(self: *GuardDb, engine: types.EngineId, now_sec: i64) bool {
        const sql = "SELECT 1 FROM engine_state WHERE engine = ?1 AND cooldown_until_sec > ?2;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return false;
        defer _ = c.sqlite3_finalize(stmt);
        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, now_sec);
        return c.sqlite3_step(stmt.?) == c.ROW;
    }

    fn checkBeforeRequest(self: *GuardDb, engine: types.EngineId, now_sec: i64, now_ms: i64) GuardDecision {
        const sql = "SELECT last_request_ms, cooldown_until_sec, consecutive_blocks FROM engine_state WHERE engine = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) {
            return .proceed;
        }
        defer _ = c.sqlite3_finalize(stmt);

        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);

        if (c.sqlite3_step(stmt.?) != c.ROW) {
            return .proceed;
        }

        const last_ms = c.sqlite3_column_int64(stmt.?, 0);
        const cooldown_until = c.sqlite3_column_int64(stmt.?, 1);
        const consec = c.sqlite3_column_int64(stmt.?, 2);

        if (cooldown_until > now_sec) {
            return .{ .skip_cooldown = .{
                .remaining_sec = cooldown_until - now_sec,
                .consecutive_blocks = consec,
            } };
        }

        // Bookings may lie in the future, so both limits are measured from the slot, not from now.
        const slot_ms = @max(now_ms, if (last_ms > 0) last_ms + intervalAfter(engine, last_ms) else 0);
        const window_opens_ms = if (windowQuota(engine)) |quota| self.windowOpensAt(ename, quota) else 0;
        if (window_opens_ms > slot_ms and window_opens_ms - now_ms > 5_000) {
            return .{ .skip_cooldown = .{
                .remaining_sec = @divTrunc(window_opens_ms - now_ms + 999, 1000),
                .consecutive_blocks = 0,
            } };
        }
        const wait_ms = @max(slot_ms, window_opens_ms) - now_ms;
        return if (wait_ms > 0) .{ .wait_ms = @intCast(wait_ms) } else .proceed;
    }

    /// When the oldest of the last `max_requests` bookings leaves the window. 0 when there are fewer.
    fn windowOpensAt(self: *GuardDb, ename: []const u8, quota: WindowQuota) i64 {
        const sql = "SELECT ts_ms FROM engine_hits WHERE engine = ?1 ORDER BY ts_ms DESC LIMIT 1 OFFSET ?2;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return 0;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, quota.max_requests - 1);
        if (c.sqlite3_step(stmt.?) != c.ROW) return 0;
        return c.sqlite3_column_int64(stmt.?, 0) + quota.window_ms;
    }

    fn recordHit(self: *GuardDb, ename: []const u8, now_ms: i64, window_ms: i64) void {
        const ins_sql = "INSERT INTO engine_hits (engine, ts_ms) VALUES (?1, ?2);";
        var ins: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, ins_sql.ptr, @intCast(ins_sql.len), &ins, null) == c.OK and ins != null) {
            defer _ = c.sqlite3_finalize(ins);
            _ = c.sqlite3_bind_text64(ins.?, 1, ename.ptr, ename.len, null, c.UTF8);
            _ = c.sqlite3_bind_int64(ins.?, 2, now_ms);
            _ = c.sqlite3_step(ins.?);
        }

        const prune_sql = "DELETE FROM engine_hits WHERE engine = ?1 AND ts_ms <= ?2;";
        var del: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, prune_sql.ptr, @intCast(prune_sql.len), &del, null) == c.OK and del != null) {
            defer _ = c.sqlite3_finalize(del);
            _ = c.sqlite3_bind_text64(del.?, 1, ename.ptr, ename.len, null, c.UTF8);
            _ = c.sqlite3_bind_int64(del.?, 2, now_ms - @max(window_ms, busy_window_ms) - 5_000);
            _ = c.sqlite3_step(del.?);
        }
    }

    pub fn recordOutcome(
        self: *GuardDb,
        engine: types.EngineId,
        outcome: types.EngineOutcome,
        now_sec: i64,
        now_ms: i64,
        retry_after_sec: i64,
    ) void {
        switch (outcome) {
            .ok => {
                self.touchLastRequest(engine.name(), now_ms);
                self.markHealthy(engine.name(), now_sec);
            },
            .err => |f| {
                if (f.kind == .cooldown or f.kind == .unsupported) return;
                if (f.kind == .rate_limited or f.kind == .blocked) {
                    const prev = self.readConsecutiveBlocks(engine.name());
                    const next_consec = prev + 1;
                    const wait_sec = backoffSeconds(f.kind, next_consec, retry_after_sec);
                    self.upsertState(engine.name(), now_ms, now_sec + wait_sec, next_consec, f.detail);
                } else {
                    // Transient network/timeout/empty: record timestamp for rate spacing without tripping circuit breaker.
                    self.touchLastRequest(engine.name(), now_ms);
                }
            },
        }
    }

    /// Keeps the cookies and the token for the next search. After a block they are dropped instead: a session that
    /// was blocked once would be blocked again after the cooldown. HTTP 429 only means "too many now", so it keeps them.
    pub fn keepSession(self: *GuardDb, allocator: std.mem.Allocator, engine: types.EngineId, outcome: types.EngineOutcome, now_sec: i64) void {
        const cookies, const token = switch (outcome) {
            .ok => |ok| .{ ok.set_cookies, ok.session_token },
            .err => |f| switch (f.kind) {
                .blocked => return self.forgetSession(engine),
                else => .{ f.set_cookies, f.session_token },
            },
        };
        self.updateCookies(allocator, engine, cookies, now_sec, default_cookie_ttl_secs);
        self.putSessionToken(engine, token orelse "", now_sec, default_token_ttl_secs);
    }

    pub fn forgetSession(self: *GuardDb, engine: types.EngineId) void {
        const ename = engine.name();
        for ([_][]const u8{ "DELETE FROM engine_cookies WHERE engine = ?1;", "DELETE FROM engine_tokens WHERE engine = ?1;" }) |sql| {
            var stmt: ?*c.Stmt = null;
            if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) continue;
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
            _ = c.sqlite3_step(stmt.?);
        }
    }

    fn readConsecutiveBlocks(self: *GuardDb, ename: []const u8) i64 {
        const sql = "SELECT consecutive_blocks FROM engine_state WHERE engine = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) {
            return 0;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        if (c.sqlite3_step(stmt.?) != c.ROW) return 0;
        return c.sqlite3_column_int64(stmt.?, 0);
    }

    fn upsertState(self: *GuardDb, ename: []const u8, last_ms: i64, cooldown_until: i64, consec: i64, reason: []const u8) void {
        const sql =
            \\INSERT INTO engine_state (engine, last_request_ms, cooldown_until_sec, consecutive_blocks, last_reason)
            \\VALUES (?1, ?2, ?3, ?4, ?5)
            \\ON CONFLICT(engine) DO UPDATE SET
            \\  last_request_ms = max(last_request_ms, excluded.last_request_ms),
            \\  cooldown_until_sec = excluded.cooldown_until_sec,
            \\  consecutive_blocks = excluded.consecutive_blocks,
            \\  last_reason = excluded.last_reason;
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, last_ms);
        _ = c.sqlite3_bind_int64(stmt.?, 3, cooldown_until);
        _ = c.sqlite3_bind_int64(stmt.?, 4, consec);
        _ = c.sqlite3_bind_text64(stmt.?, 5, reason.ptr, reason.len, null, c.UTF8);
        _ = c.sqlite3_step(stmt.?);
    }

    /// The browser that the engine has not refused last.
    pub fn identityFor(self: *GuardDb, engine: types.EngineId) types.Identity {
        const sql = "SELECT identity FROM engine_identities WHERE engine = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return .chrome;
        defer _ = c.sqlite3_finalize(stmt);
        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        if (c.sqlite3_step(stmt.?) != c.ROW) return .chrome;
        const ptr = c.sqlite3_column_text(stmt.?, 0) orelse return .chrome;
        const len = c.sqlite3_column_bytes(stmt.?, 0);
        return std.meta.stringToEnum(types.Identity, ptr[0..@intCast(@max(len, 0))]) orelse .chrome;
    }

    /// The engine refused `refused`. Returns the browser to ask as from now on. Another search may have changed it
    /// already; then that choice stays.
    pub fn changeIdentity(self: *GuardDb, engine: types.EngineId, refused: types.Identity) types.Identity {
        const current = self.identityFor(engine);
        if (current != refused) return current;
        const next = refused.next();
        const sql = "INSERT INTO engine_identities (engine, identity) VALUES (?1, ?2) ON CONFLICT(engine) DO UPDATE SET identity = excluded.identity;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return next;
        defer _ = c.sqlite3_finalize(stmt);
        const ename = engine.name();
        const iname = @tagName(next);
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_text64(stmt.?, 2, iname.ptr, iname.len, null, c.UTF8);
        _ = c.sqlite3_step(stmt.?);
        return next;
    }

    /// Counts a request that was sent without a booking.
    pub fn countRequest(self: *GuardDb, engine: types.EngineId, now_ms: i64) void {
        self.touchLastRequest(engine.name(), now_ms);
        if (windowQuota(engine)) |q| self.recordHit(engine.name(), now_ms, q.window_ms);
    }

    /// An answer that was already on its way must not end a cooldown that another request has just started.
    fn markHealthy(self: *GuardDb, ename: []const u8, now_sec: i64) void {
        const sql =
            \\UPDATE engine_state SET cooldown_until_sec = 0, consecutive_blocks = 0, last_reason = 'ok'
            \\WHERE engine = ?1 AND cooldown_until_sec <= ?2;
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, now_sec);
        _ = c.sqlite3_step(stmt.?);
    }

    /// Never moves back, because a later slot may be booked already.
    fn touchLastRequest(self: *GuardDb, ename: []const u8, last_ms: i64) void {
        const sql =
            \\INSERT INTO engine_state (engine, last_request_ms, cooldown_until_sec, consecutive_blocks, last_reason)
            \\VALUES (?1, ?2, 0, 0, '')
            \\ON CONFLICT(engine) DO UPDATE SET last_request_ms = max(last_request_ms, excluded.last_request_ms);
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 2, last_ms);
        _ = c.sqlite3_step(stmt.?);
    }

    const CachedItem = struct {
        url: []const u8,
        title: []const u8,
        content: []const u8,
        position: usize,
        published_date: ?[]const u8 = null,
        host: []const u8 = "",
    };

    pub fn buildCacheKey(
        allocator: std.mem.Allocator,
        engine: types.EngineId,
        req: types.SearchRequest,
        is_japanese: bool,
    ) ![]u8 {
        const lang = req.language orelse if (is_japanese) "ja" else "en";
        const tr = @tagName(req.time_range);
        const q = std.mem.trim(u8, req.query, " \t\r\n");
        return std.fmt.allocPrint(allocator, "{s}|{s}|{s}|{s}", .{ engine.name(), lang, tr, q });
    }

    pub fn getCachedResults(
        self: *GuardDb,
        arena: std.mem.Allocator,
        engine: types.EngineId,
        key: []const u8,
        now_sec: i64,
    ) ?[]types.RawResult {
        const sql = "SELECT payload_json, expires_at FROM query_cache WHERE cache_key = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) {
            return null;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text64(stmt.?, 1, key.ptr, key.len, null, c.UTF8);
        if (c.sqlite3_step(stmt.?) != c.ROW) return null;

        const expires_at = c.sqlite3_column_int64(stmt.?, 1);
        if (expires_at <= now_sec) return null;

        const ptr = c.sqlite3_column_text(stmt.?, 0) orelse return null;
        const len_c = c.sqlite3_column_bytes(stmt.?, 0);
        if (len_c <= 0) return null;
        const json_slice = ptr[0..@intCast(len_c)];

        // SQLite frees `json_slice` with the statement, so no string may point into it.
        const parsed = std.json.parseFromSlice([]CachedItem, arena, json_slice, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return null;

        var out = arena.alloc(types.RawResult, parsed.value.len) catch return null;
        for (parsed.value, 0..) |item, idx| {
            out[idx] = .{
                .url = item.url,
                .title = item.title,
                .content = item.content,
                .engine = engine,
                .position = item.position,
                .published_date = item.published_date,
                .host = item.host,
            };
        }
        return out;
    }

    pub fn putCachedResults(
        self: *GuardDb,
        allocator: std.mem.Allocator,
        key: []const u8,
        items: []const types.RawResult,
        now_sec: i64,
        ttl_sec: i64,
    ) void {
        if (items.len == 0 or ttl_sec <= 0) return;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);

        var writer = std.Io.Writer.Allocating.init(allocator);
        defer writer.deinit();

        var js: std.json.Stringify = .{ .writer = &writer.writer };
        js.beginArray() catch return;
        for (items) |it| {
            js.beginObject() catch return;
            js.objectField("url") catch return;
            js.write(it.url) catch return;
            js.objectField("title") catch return;
            js.write(it.title) catch return;
            js.objectField("content") catch return;
            js.write(it.content) catch return;
            js.objectField("position") catch return;
            js.write(it.position) catch return;
            if (it.published_date) |pd| {
                js.objectField("published_date") catch return;
                js.write(pd) catch return;
            }
            if (it.host.len > 0) {
                js.objectField("host") catch return;
                js.write(it.host) catch return;
            }
            js.endObject() catch return;
        }
        js.endArray() catch return;

        const payload = writer.written();
        const sql =
            \\INSERT INTO query_cache (cache_key, payload_json, expires_at)
            \\VALUES (?1, ?2, ?3)
            \\ON CONFLICT(cache_key) DO UPDATE SET
            \\  payload_json = excluded.payload_json,
            \\  expires_at = excluded.expires_at;
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_bind_text64(stmt.?, 1, key.ptr, key.len, null, c.UTF8);
        _ = c.sqlite3_bind_text64(stmt.?, 2, payload.ptr, payload.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now_sec + ttl_sec);
        _ = c.sqlite3_step(stmt.?);
    }

    pub fn getCookieHeader(self: *GuardDb, allocator: std.mem.Allocator, engine: types.EngineId, now_sec: i64) ?CookieLease {
        const sql = "SELECT cookie_header, expires_at FROM engine_cookies WHERE engine = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) {
            return null;
        }
        defer _ = c.sqlite3_finalize(stmt);

        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        if (c.sqlite3_step(stmt.?) != c.ROW) return null;

        const expires_at = c.sqlite3_column_int64(stmt.?, 1);
        if (expires_at <= now_sec) return null;

        const ptr = c.sqlite3_column_text(stmt.?, 0) orelse return null;
        const len_c = c.sqlite3_column_bytes(stmt.?, 0);
        if (len_c <= 0) return null;
        const dup = allocator.dupe(u8, ptr[0..@intCast(len_c)]) catch return null;
        return .{ .header = dup };
    }

    pub fn updateCookies(
        self: *GuardDb,
        allocator: std.mem.Allocator,
        engine: types.EngineId,
        set_cookies: []const []const u8,
        now_sec: i64,
        ttl_sec: i64,
    ) void {
        if (set_cookies.len == 0 or ttl_sec <= 0) return;

        var existing = self.getCookieHeader(allocator, engine, now_sec);
        defer if (existing) |*ex| ex.deinit(allocator);

        const merged = mergeSetCookies(allocator, if (existing) |ex| ex.header else "", set_cookies) catch return;
        defer {
            std.crypto.secureZero(u8, merged);
            allocator.free(merged);
        }
        if (merged.len == 0) return;

        const sql =
            \\INSERT INTO engine_cookies (engine, cookie_header, expires_at)
            \\VALUES (?1, ?2, ?3)
            \\ON CONFLICT(engine) DO UPDATE SET
            \\  cookie_header = excluded.cookie_header,
            \\  expires_at = excluded.expires_at;
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);

        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_text64(stmt.?, 2, merged.ptr, merged.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now_sec + ttl_sec);
        _ = c.sqlite3_step(stmt.?);
    }

    pub fn getSessionToken(self: *GuardDb, allocator: std.mem.Allocator, engine: types.EngineId, now_sec: i64) ?CookieLease {
        const sql = "SELECT token, expires_at FROM engine_tokens WHERE engine = ?1;";
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) {
            return null;
        }
        defer _ = c.sqlite3_finalize(stmt);

        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        if (c.sqlite3_step(stmt.?) != c.ROW) return null;

        const expires_at = c.sqlite3_column_int64(stmt.?, 1);
        if (expires_at <= now_sec) return null;

        const ptr = c.sqlite3_column_text(stmt.?, 0) orelse return null;
        const len_c = c.sqlite3_column_bytes(stmt.?, 0);
        if (len_c <= 0) return null;
        const dup = allocator.dupe(u8, ptr[0..@intCast(len_c)]) catch return null;
        return .{ .header = dup };
    }

    pub fn putSessionToken(self: *GuardDb, engine: types.EngineId, token: []const u8, now_sec: i64, ttl_sec: i64) void {
        if (token.len == 0 or ttl_sec <= 0) return;
        const sql =
            \\INSERT INTO engine_tokens (engine, token, expires_at)
            \\VALUES (?1, ?2, ?3)
            \\ON CONFLICT(engine) DO UPDATE SET
            \\  token = excluded.token,
            \\  expires_at = excluded.expires_at;
        ;
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.OK or stmt == null) return;
        defer _ = c.sqlite3_finalize(stmt);

        const ename = engine.name();
        _ = c.sqlite3_bind_text64(stmt.?, 1, ename.ptr, ename.len, null, c.UTF8);
        _ = c.sqlite3_bind_text64(stmt.?, 2, token.ptr, token.len, null, c.UTF8);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now_sec + ttl_sec);
        _ = c.sqlite3_step(stmt.?);
    }
};

/// Pure helper: merges `Set-Cookie` headers into an existing `Cookie` header string,
/// keeping only `name=value` pairs (stripping Path/HttpOnly/Expires attributes) and
/// updating duplicate names in place.
pub fn mergeSetCookies(
    allocator: std.mem.Allocator,
    existing_header: []const u8,
    set_cookies: []const []const u8,
) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    var vals: std.ArrayList([]const u8) = .empty;
    defer vals.deinit(allocator);

    // Parse existing `k=v; k2=v2`.
    var it = std.mem.splitScalar(u8, existing_header, ';');
    while (it.next()) |part| {
        const kv = std.mem.trim(u8, part, " \t\r\n");
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = std.mem.trim(u8, kv[0..eq], " \t");
        const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
        if (k.len == 0) continue;
        try upsertCookiePair(allocator, &names, &vals, k, v);
    }

    // Apply incoming `Set-Cookie` values (only the first `;`-delimited segment is `name=value`).
    for (set_cookies) |sc| {
        const semi = std.mem.indexOfScalar(u8, sc, ';') orelse sc.len;
        const kv = std.mem.trim(u8, sc[0..semi], " \t\r\n");
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = std.mem.trim(u8, kv[0..eq], " \t");
        const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
        if (k.len == 0) continue;
        try upsertCookiePair(allocator, &names, &vals, k, v);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;
    for (names.items, vals.items) |k, v| {
        if (v.len == 0) continue;
        if (!first) try out.appendSlice(allocator, "; ");
        first = false;
        try out.appendSlice(allocator, k);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, v);
    }
    return out.toOwnedSlice(allocator);
}

fn upsertCookiePair(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    vals: *std.ArrayList([]const u8),
    k: []const u8,
    v: []const u8,
) !void {
    for (names.items, 0..) |existing_k, idx| {
        if (std.mem.eql(u8, existing_k, k)) {
            vals.items[idx] = v;
            return;
        }
    }
    try names.append(allocator, k);
    try vals.append(allocator, v);
}

/// Opens the persistent state DB under `state_dir` (or `$XDG_CACHE_HOME/zigxng` / `$HOME/.cache/zigxng`).
/// Returns null gracefully if no writable cache directory is available.
pub fn openDefault(allocator: std.mem.Allocator, io: std.Io, state_dir: ?[]const u8) ?GuardDb {
    const dir_path = state_dir orelse return null;
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch return null;
    const db_path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_path, db_file_name }, 0) catch return null;
    defer allocator.free(db_path);
    return GuardDb.open(db_path) catch null;
}

test "a refused identity is followed by the next, once per refusal" {
    const t = std.testing;
    var db: GuardDb = try .openInMemory();
    defer db.close();
    try t.expectEqual(.chrome, db.identityFor(.brave));
    try t.expectEqual(.firefox, db.changeIdentity(.brave, .chrome));
    // A second search that was refused as Chrome at the same time.
    try t.expectEqual(.firefox, db.changeIdentity(.brave, .chrome));
    try t.expectEqual(.safari, db.changeIdentity(.brave, .firefox));
    try t.expectEqual(.chrome, db.changeIdentity(.brave, .safari));
    try t.expectEqual(.chrome, db.identityFor(.ddg));
}

test "exponential backoff respects Retry-After and caps" {
    const t = std.testing;
    try t.expectEqual(@as(i64, 60), backoffSeconds(.rate_limited, 1, 0));
    try t.expectEqual(@as(i64, 120), backoffSeconds(.rate_limited, 2, 0));
    try t.expectEqual(@as(i64, 240), backoffSeconds(.rate_limited, 3, 0));
    try t.expectEqual(@as(i64, 180), backoffSeconds(.blocked, 1, 0));
    try t.expectEqual(@as(i64, 360), backoffSeconds(.blocked, 2, 0));
    try t.expectEqual(@as(i64, 90), backoffSeconds(.rate_limited, 1, 90));
    try t.expectEqual(@as(i64, 3600), backoffSeconds(.rate_limited, 1, 99999));
}

test "circuit breaker skips during cooldown and recovers after expiry" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    try t.expectEqual(GuardDecision.proceed, db.reserve(.brave, 1000, 1_000_000, 10_000));

    db.recordOutcome(.brave, .{ .err = .{ .engine = .brave, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429 } }, 1000, 1_000_000, 0);

    // 10 seconds later: must skip without network traffic
    switch (db.reserve(.brave, 1010, 1_010_000, 10_000)) {
        .skip_cooldown => |cd| {
            try t.expectEqual(@as(i64, 50), cd.remaining_sec);
            try t.expectEqual(@as(i64, 1), cd.consecutive_blocks);
        },
        else => return error.TestUnexpectedResult,
    }

    // After cooldown expires: proceeds and resets on ok
    try t.expectEqual(GuardDecision.proceed, db.reserve(.brave, 1061, 1_061_000, 10_000));
    db.recordOutcome(.brave, .{ .ok = .{ .results = &.{}, .elapsed_ms = 200 } }, 1061, 1_061_000, 0);

    // 500ms later: polite spacing kicks in for Brave
    switch (db.reserve(.brave, 1061, 1_061_500, 10_000)) {
        .wait_ms => |w| try t.expectEqual(@as(u64, @intCast(intervalAfter(.brave, 1_061_000) - 500)), w),
        else => return error.TestUnexpectedResult,
    }
}

test "query cache stores, retrieves, and expires results" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    const items = [_]types.RawResult{
        .{ .url = "https://ziglang.org/", .title = "Zig", .content = "Systems lang", .engine = .bing, .position = 1 },
    };
    db.putCachedResults(t.allocator, "bing|en|any|zig", &items, 2000, 600);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const hit = db.getCachedResults(arena.allocator(), .bing, "bing|en|any|zig", 2100) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 1), hit.len);
    try t.expectEqualStrings("https://ziglang.org/", hit[0].url);
    try t.expectEqualStrings("Zig", hit[0].title);

    // Expired at t=2601
    try t.expect(db.getCachedResults(arena.allocator(), .bing, "bing|en|any|zig", 2601) == null);
}

test "cookie jar merges Set-Cookie headers, expires cleanly, and zeroizes on deinit" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    const sc1 = [_][]const u8{
        "MUID=abc123; Path=/; HttpOnly; Secure",
        "SRCHHPGUSR=SRCHLANG=ja; Path=/; SameSite=None",
    };
    db.updateCookies(t.allocator, .bing, &sc1, 3000, 1800);

    var lease1 = db.getCookieHeader(t.allocator, .bing, 3100) orelse return error.TestUnexpectedResult;
    defer lease1.deinit(t.allocator);
    try t.expectEqualStrings("MUID=abc123; SRCHHPGUSR=SRCHLANG=ja", lease1.header);

    // Update existing cookie and add a new one
    const sc2 = [_][]const u8{
        "MUID=xyz999; Path=/",
        "NEW=1; HttpOnly",
    };
    db.updateCookies(t.allocator, .bing, &sc2, 3200, 1800);

    var lease2 = db.getCookieHeader(t.allocator, .bing, 3300) orelse return error.TestUnexpectedResult;
    defer lease2.deinit(t.allocator);
    try t.expectEqualStrings("MUID=xyz999; SRCHHPGUSR=SRCHLANG=ja; NEW=1", lease2.header);

    // Expired at t=5001
    try t.expect(db.getCookieHeader(t.allocator, .bing, 5001) == null);
}

test "brave rolling 60s window caps at 5 requests and recovers cleanly" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    // 5 requests spaced 6s apart (30s total) all succeed
    var i: i64 = 0;
    while (i < 5) : (i += 1) {
        const sec = 10_000 + i * 6;
        const ms = sec * 1000;
        try t.expectEqual(GuardDecision.proceed, db.reserve(.brave, sec, ms, 10_000));
        db.recordOutcome(.brave, .{ .ok = .{ .results = &.{}, .elapsed_ms = 200 } }, sec, ms, 0);
    }

    // 6th request at +36s (24s left in window): skips gracefully with consecutive_blocks = 0
    switch (db.reserve(.brave, 10_036, 10_036_000, 10_000)) {
        .skip_cooldown => |cd| {
            try t.expectEqual(@as(i64, 0), cd.consecutive_blocks);
            try t.expect(cd.remaining_sec >= 20 and cd.remaining_sec <= 25);
        },
        else => return error.TestUnexpectedResult,
    }

    // At +57s (3s left in window): short wait_ms (3000ms)
    switch (db.reserve(.brave, 10_057, 10_057_000, 0)) {
        .skip_spacing => |w| try t.expectEqual(@as(u64, 3000), w),
        else => return error.TestUnexpectedResult,
    }

    // At +61s (oldest hit rolled out of 60s window): proceeds again
    try t.expectEqual(GuardDecision.proceed, db.reserve(.brave, 10_061, 10_061_000, 10_000));
}

test "session token stores, retrieves, updates, and expires" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    db.putSessionToken(.startpage, "tok_abc123", 4000, 900);
    var lease = db.getSessionToken(t.allocator, .startpage, 4100) orelse return error.TestUnexpectedResult;
    defer lease.deinit(t.allocator);
    try t.expectEqualStrings("tok_abc123", lease.header);

    db.putSessionToken(.startpage, "tok_next456", 4200, 900);
    var lease2 = db.getSessionToken(t.allocator, .startpage, 4300) orelse return error.TestUnexpectedResult;
    defer lease2.deinit(t.allocator);
    try t.expectEqualStrings("tok_next456", lease2.header);

    // Expired at 5101
    try t.expect(db.getSessionToken(t.allocator, .startpage, 5101) == null);
}

/// How long each of `n` searches started at `now_ms` waits.
fn testSlots(comptime n: usize, engine: types.EngineId, now_ms: i64) [n]u64 {
    var out: [n]u64 = undefined;
    var at = now_ms;
    for (&out) |*slot| {
        slot.* = @intCast(at - now_ms);
        at += intervalAfter(engine, at);
    }
    return out;
}

test "the interval varies, but never falls below the minimum" {
    const t = std.testing;
    var shortest: i64 = std.math.maxInt(i64);
    var longest: i64 = 0;
    for (0..500) |i| {
        const interval = intervalAfter(.brave, 1_000_000 + @as(i64, @intCast(i)) * 7_001);
        shortest = @min(shortest, interval);
        longest = @max(longest, interval);
    }
    try t.expect(shortest >= 5_000 and shortest < 5_200);
    try t.expect(longest <= 6_500 and longest > 6_300);
}

test "searches at the same time get separate slots, and a refused one takes none" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();

    // Nothing has answered yet, so only the bookings can keep these apart.
    try t.expectEqual(GuardDecision.proceed, db.reserve(.wikipedia, 100, 100_000, 3_000));
    const slots = testSlots(4, .wikipedia, 100_000);
    try t.expectEqual(GuardDecision{ .wait_ms = slots[1] }, db.reserve(.wikipedia, 100, 100_000, 3_000));
    try t.expectEqual(GuardDecision{ .wait_ms = slots[2] }, db.reserve(.wikipedia, 100, 100_000, 3_000));
    try t.expectEqual(GuardDecision{ .skip_spacing = slots[3] }, db.reserve(.wikipedia, 100, 100_000, 1_200));

    // The first answer arrives before the later slots and must not free them.
    db.recordOutcome(.wikipedia, .{ .ok = .{ .results = &.{}, .elapsed_ms = 500 } }, 100, 100_500, 0);
    try t.expectEqual(GuardDecision{ .wait_ms = slots[3] - 500 }, db.reserve(.wikipedia, 100, 100_500, 4_000));
}

test "an engine is busy after many requests in a few minutes" {
    var db = try GuardDb.openInMemory();
    defer db.close();
    var now_ms: i64 = 1_000_000;
    for (0..busy_requests) |_| {
        try std.testing.expect(!db.isBusy(.yahoo_jp, now_ms));
        now_ms += 2_000;
        try std.testing.expectEqual(GuardDecision.proceed, db.reserve(.yahoo_jp, @divTrunc(now_ms, 1000), now_ms, 0));
    }
    try std.testing.expect(db.isBusy(.yahoo_jp, now_ms));
    try std.testing.expect(!db.isBusy(.yahoo_jp, now_ms + busy_window_ms));
}

test "a stopped search keeps its session, and a refused one drops it" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();
    const stopped: types.EngineFailure = .{ .engine = .startpage, .kind = .timeout, .detail = "stopped", .set_cookies = &.{"pass=1; Path=/"}, .session_token = "token" };
    db.keepSession(t.allocator, .startpage, .{ .err = stopped }, 1000);
    var cookies = db.getCookieHeader(t.allocator, .startpage, 1001).?;
    defer cookies.deinit(t.allocator);
    var token = db.getSessionToken(t.allocator, .startpage, 1001).?;
    defer token.deinit(t.allocator);
    try t.expectEqualStrings("pass=1", cookies.header);
    try t.expectEqualStrings("token", token.header);

    db.keepSession(t.allocator, .startpage, .{ .err = .{ .engine = .startpage, .kind = .blocked, .detail = "captcha" } }, 1002);
    try t.expectEqual(null, db.getCookieHeader(t.allocator, .startpage, 1003));
    try t.expectEqual(null, db.getSessionToken(t.allocator, .startpage, 1003));
}

test "HTTP 429 keeps the cookies it came with, and HTTP 403 drops them" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();
    db.keepSession(t.allocator, .yahoo_jp, .{ .err = .{ .engine = .yahoo_jp, .kind = .rate_limited, .detail = "HTTP 429", .http_status = 429, .set_cookies = &.{"B=1; Path=/"}, .session_token = "token" } }, 1000);
    var cookies = db.getCookieHeader(t.allocator, .yahoo_jp, 1001).?;
    defer cookies.deinit(t.allocator);
    var token = db.getSessionToken(t.allocator, .yahoo_jp, 1001).?;
    defer token.deinit(t.allocator);
    try t.expectEqualStrings("B=1", cookies.header);
    try t.expectEqualStrings("token", token.header);

    db.keepSession(t.allocator, .yahoo_jp, .{ .err = .{ .engine = .yahoo_jp, .kind = .blocked, .detail = "HTTP 403", .http_status = 403, .set_cookies = &.{"B=2; Path=/"} } }, 1002);
    try t.expectEqual(null, db.getCookieHeader(t.allocator, .yahoo_jp, 1003));
    try t.expectEqual(null, db.getSessionToken(t.allocator, .yahoo_jp, 1003));
}

test "yahoo_jp gets 60 requests in five minutes" {
    try std.testing.expectEqual(WindowQuota{ .max_requests = 60, .window_ms = 300_000 }, windowQuota(.yahoo_jp).?);
}

test "a late answer does not end a cooldown" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();
    db.recordOutcome(.brave, .{ .err = .{ .engine = .brave, .kind = .rate_limited, .detail = "HTTP 429" } }, 1000, 1_000_000, 0);
    db.recordOutcome(.brave, .{ .ok = .{ .results = &.{}, .elapsed_ms = 900 } }, 1001, 1_001_000, 0);
    try t.expect(db.reserve(.brave, 1002, 1_002_000, 10_000) == .skip_cooldown);
}

test "threads sharing one connection never book the same slot" {
    const t = std.testing;
    var db = try GuardDb.openInMemory();
    defer db.close();
    const Booker = struct {
        fn run(shared: *GuardDb, waits: *u64) void {
            waits.* = switch (shared.reserve(.wikipedia, 100, 100_000, 60_000)) {
                .proceed => 0,
                .wait_ms => |w| w,
                else => std.math.maxInt(u64),
            };
        }
    };
    var waits: [8]u64 = undefined;
    var threads: [8]std.Thread = undefined;
    for (&threads, &waits) |*thread, *wait| thread.* = try std.Thread.spawn(.{}, Booker.run, .{ &db, wait });
    for (threads) |thread| thread.join();
    std.mem.sort(u64, &waits, {}, std.sort.asc(u64));
    try t.expectEqualSlices(u64, &testSlots(8, .wikipedia, 100_000), &waits);
}

test "a few searches at once go out together, and the window holds back the rest" {
    var db = try GuardDb.openInMemory();
    defer db.close();
    try std.testing.expectEqual(GuardDecision.proceed, db.reserve(.yahoo_jp, 100, 100_000, 60_000));
    const slots = testSlots(60, .yahoo_jp, 100_000);
    for (slots[1..]) |slot| {
        try std.testing.expectEqual(GuardDecision{ .wait_ms = slot }, db.reserve(.yahoo_jp, 100, 100_000, 60_000));
    }
    try std.testing.expect(db.reserve(.yahoo_jp, 100, 100_000, 60_000) == .skip_cooldown);
    // Later, the next slots open one by one as the first ones leave the window, not all at the same time.
    try std.testing.expectEqual(GuardDecision{ .wait_ms = 2_000 }, db.reserve(.yahoo_jp, 398, 398_000, 60_000));
    try std.testing.expectEqual(GuardDecision{ .wait_ms = 2_000 + slots[1] }, db.reserve(.yahoo_jp, 398, 398_000, 60_000));
}

test "cached results own their strings" {
    var db = try GuardDb.openInMemory();
    defer db.close();
    const item: types.RawResult = .{ .url = "https://ziglang.org/", .title = "Zig", .content = "text", .engine = .brave, .position = 1, .published_date = "2026-12-27", .host = "ziglang.org" };
    db.putCachedResults(std.testing.allocator, "k", &.{item}, 100, 60);

    var buf: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const got = db.getCachedResults(fixed.allocator(), .brave, "k", 120) orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ got[0].url, got[0].title, got[0].content, got[0].published_date.?, got[0].host }) |text| {
        try std.testing.expect(fixed.ownsSlice(@constCast(text)));
    }
    try std.testing.expectEqualStrings("ziglang.org", got[0].host);
}
