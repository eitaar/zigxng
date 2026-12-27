//! Loopback-only HTTP/1.1 search server (`zigxng serve`), the RustXNG drop-in for local clients.
//! One short-lived connection per request; every response closes the connection.

const std = @import("std");
const types = @import("types.zig");
const runner = @import("runner.zig");
const output = @import("output.zig");
const guard = @import("guard.zig");

const sys = @import("shared/sys.zig");

const posix = std.posix;

pub const ServerConfig = struct {
    bind: []const u8,
    port: u16,
    proxy: ?[]const u8 = null,
    github_token: ?[]const u8 = null,
    marginalia_api_key: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    timeout_ms: u31 = 12_000,
};

const max_head_bytes = 16 * 1024;
const max_results_limit = 30;
/// Each search spawns up to 24 engine threads, so further clients wait in the kernel backlog.
const max_connections = 8;
/// Deadline for the whole request head, so a client that drips bytes cannot hold a slot.
const read_deadline_ms = 5_000;
const write_deadline_ms = 10_000;
const drain_deadline_ms = 3_000;
const stop_check_ms = 500;

const BindAddress = union(enum) { ip4_loopback, ip6_loopback };

fn parseBind(text: []const u8) ?BindAddress {
    if (std.mem.eql(u8, text, "127.0.0.1") or std.ascii.eqlIgnoreCase(text, "localhost")) return .ip4_loopback;
    if (std.mem.eql(u8, text, "::1") or std.mem.eql(u8, text, "[::1]")) return .ip6_loopback;
    return null;
}

const Reply = struct { status: std.http.Status, message: []const u8 };

const Route = union(enum) {
    health,
    search: types.SearchRequest,
    fail: Reply,
};

const Head = struct {
    method: []const u8,
    target: []const u8,
    /// Null when the Host header is absent or repeated.
    host: ?[]const u8,
};

fn parseHead(bytes: []const u8) ?Head {
    var lines = std.mem.splitSequence(u8, bytes, "\r\n");
    var parts = std.mem.splitScalar(u8, lines.first(), ' ');
    const method = parts.first();
    const target = parts.next() orelse return null;
    const version = parts.next() orelse return null;
    if (method.len == 0 or target.len == 0 or parts.next() != null) return null;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return null;

    var host: ?[]const u8 = null;
    var host_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "host")) continue;
        host = std.mem.trim(u8, line[colon + 1 ..], " \t");
        host_count += 1;
    }
    return .{ .method = method, .target = target, .host = if (host_count == 1) host else null };
}

/// Guards against DNS rebinding: a web page can reach 127.0.0.1, but not with a loopback Host.
fn isLoopbackHost(host: []const u8) bool {
    for ([_][]const u8{ "127.0.0.1", "localhost", "[::1]" }) |name| {
        if (!std.ascii.startsWithIgnoreCase(host, name)) continue;
        const rest = host[name.len..];
        if (rest.len == 0) return true;
        if (rest[0] != ':') return false;
        _ = std.fmt.parseInt(u16, rest[1..], 10) catch return false;
        return true;
    }
    return false;
}

fn route(arena: std.mem.Allocator, bytes: []const u8, cfg: ServerConfig) !Route {
    const head = parseHead(bytes) orelse return fail(.bad_request, "malformed HTTP request");
    const host = head.host orelse return fail(.forbidden, "exactly one Host header is required");
    if (!isLoopbackHost(host)) return fail(.forbidden, "Host must be a loopback name");
    if (!std.mem.eql(u8, head.method, "GET") and !std.mem.eql(u8, head.method, "HEAD")) {
        return fail(.method_not_allowed, "only GET and HEAD are supported");
    }

    const mark = std.mem.indexOfScalar(u8, head.target, '?') orelse head.target.len;
    const path = head.target[0..mark];
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/healthz")) return .health;
    if (!std.mem.eql(u8, path, "/search")) return fail(.not_found, "not found");
    return parseSearch(arena, if (mark < head.target.len) head.target[mark + 1 ..] else "", cfg);
}

fn fail(status: std.http.Status, message: []const u8) Route {
    return .{ .fail = .{ .status = status, .message = message } };
}

const Param = enum { q, max_results, include_domains, exclude_domains, engines, language, time_range, format, no_cache };

/// Empty values count as absent, because form-style clients send `time_range=`.
fn parseSearch(arena: std.mem.Allocator, query_string: []const u8, cfg: ServerConfig) !Route {
    var req: types.SearchRequest = .{
        .query = "",
        .explain = true,
        .timeout_ms = cfg.timeout_ms,
        .proxy = cfg.proxy,
        .github_token = cfg.github_token,
        .marginalia_api_key = cfg.marginalia_api_key,
        .state_dir = cfg.state_dir,
    };
    var engines: std.ArrayList(types.EngineId) = .empty;
    var include: std.ArrayList([]const u8) = .empty;
    var exclude: std.ArrayList([]const u8) = .empty;

    var pairs = std.mem.splitScalar(u8, query_string, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const param = std.meta.stringToEnum(Param, try decode(arena, pair[0..eq])) orelse continue;
        const value = std.mem.trim(u8, try decode(arena, pair[eq + 1 ..]), " \t\r\n");
        if (value.len == 0) continue;
        if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) {
            return fail(.bad_request, "parameters must be UTF-8 text");
        }
        switch (param) {
            .q => req.query = value,
            .max_results => {
                const n = std.fmt.parseInt(i64, value, 10) catch return fail(.bad_request, "max_results must be an integer");
                req.max_results = @intCast(std.math.clamp(n, 1, max_results_limit));
            },
            .include_domains => try appendList(arena, &include, value),
            .exclude_domains => try appendList(arena, &exclude, value),
            .engines => {
                var names: std.ArrayList([]const u8) = .empty;
                try appendList(arena, &names, value);
                for (names.items) |name| {
                    const id = types.EngineId.fromName(name) orelse
                        return fail(.bad_request, try std.fmt.allocPrint(arena, "unknown engine: {s}", .{name}));
                    if (std.mem.indexOfScalar(types.EngineId, engines.items, id) == null) try engines.append(arena, id);
                }
            },
            // SearXNG clients use "auto" and "all" to mean "no language hint".
            .language => req.language = if (std.ascii.eqlIgnoreCase(value, "auto") or std.ascii.eqlIgnoreCase(value, "all")) null else value,
            .time_range => req.time_range = types.TimeRange.fromStr(value) orelse
                return fail(.bad_request, "time_range must be day, week, month or year"),
            .format => if (!std.mem.eql(u8, value, "json")) return fail(.bad_request, "only format=json is supported"),
            .no_cache => req.no_cache = std.mem.eql(u8, value, "1"),
        }
    }
    if (req.query.len == 0) return fail(.bad_request, "missing required parameter: q");
    req.engines = engines.items;
    req.include_domains = include.items;
    req.exclude_domains = exclude.items;
    return .{ .search = req };
}

fn decode(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const buf = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, buf, '+', ' ');
    return std.Uri.percentDecodeInPlace(buf);
}

fn appendList(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), csv: []const u8) !void {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " ");
        if (item.len > 0) try list.append(arena, item);
    }
}

/// 503 when no engine could answer, so an outage never reads as "no results".
/// `doc_catalog` is compiled in and always answers, so it says nothing about an outage.
fn searchStatus(resp: types.SearchResponse) std.http.Status {
    if (resp.results.len > 0) return .ok;
    for (resp.engines_ok) |engine| {
        if (engine != .doc_catalog) return .ok;
    }
    var outage = false;
    for (resp.failures) |f| {
        if (f.engine == .doc_catalog) continue;
        if (f.kind == .empty) return .ok;
        outage = true;
    }
    return if (outage) .service_unavailable else .ok;
}

const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: ServerConfig,
    /// Shared by all requests: SQLite runs in serialized mode and the runner's
    /// engine threads already share one handle.
    guard_db: ?*guard.GuardDb,
    active: std.atomic.Value(u32) = .init(0),

    fn serveConnection(self: *Server, fd: sys.Socket) void {
        defer _ = self.active.fetchSub(1, .release);
        defer sys.close(fd);
        self.handle(fd) catch |err| std.log.warn("request failed: {s}", .{@errorName(err)});
    }

    fn handle(self: *Server, fd: sys.Socket) !void {
        var arena_owner = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_owner.deinit();
        const arena = arena_owner.allocator();

        var buf: [max_head_bytes]u8 = undefined;
        const head = readHead(self.io, fd, &buf) catch |err| switch (err) {
            error.Closed => return,
            error.Timeout => return self.respondError(arena, fd, .{ .status = .request_timeout, .message = "request head timed out" }),
            error.HeadTooLarge => return self.respondError(arena, fd, .{ .status = .request_header_fields_too_large, .message = "request head exceeds 16 KiB" }),
        };
        const head_only = std.mem.startsWith(u8, head, "HEAD ");

        switch (try route(arena, head, self.cfg)) {
            .health => try self.respond(arena, fd, .ok, "{\"status\":\"ok\"}\n", head_only),
            .fail => |reply| try self.respondError(arena, fd, reply),
            .search => |req| {
                var res = runner.executeSearchWithGuard(self.gpa, self.io, req, self.guard_db) catch |err| {
                    std.log.warn("search failed: {s}", .{@errorName(err)});
                    return self.respondError(arena, fd, .{ .status = .internal_server_error, .message = "search failed" });
                };
                defer res.deinit();
                var body: std.Io.Writer.Allocating = .init(arena);
                try output.writeResponse(&body.writer, res.response, .json, req.explain);
                try self.respond(arena, fd, searchStatus(res.response), body.written(), head_only);
            },
        }
    }

    fn respondError(self: *Server, arena: std.mem.Allocator, fd: sys.Socket, reply: Reply) !void {
        var body: std.Io.Writer.Allocating = .init(arena);
        var js: std.json.Stringify = .{ .writer = &body.writer };
        try js.write(.{ .@"error" = reply.message });
        try body.writer.writeByte('\n');
        try self.respond(arena, fd, reply.status, body.written(), false);

        // Closing with unread request bytes resets the connection and can drop the reply.
        sys.shutdownSend(fd);
        const deadline = nowMs(self.io) + 500;
        var sink: [4096]u8 = undefined;
        while (waitReady(self.io, fd, sys.POLL.IN, deadline)) {
            if (sys.recv(fd, &sink) <= 0) break;
        }
    }

    fn respond(self: *Server, arena: std.mem.Allocator, fd: sys.Socket, status: std.http.Status, body: []const u8, head_only: bool) !void {
        const allow = if (status == .method_not_allowed) "Allow: GET, HEAD\r\n" else "";
        const message = try std.fmt.allocPrint(
            arena,
            "HTTP/1.1 {d} {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\n{s}Connection: close\r\n\r\n{s}",
            .{ @backingInt(status), status.phrase() orelse "", body.len, allow, if (head_only) "" else body },
        );
        const deadline = nowMs(self.io) + write_deadline_ms;
        var rest: []const u8 = message;
        while (rest.len > 0) {
            if (!waitReady(self.io, fd, sys.POLL.OUT, deadline)) return error.WriteTimeout;
            const n = sys.send(fd, rest);
            if (n > 0) {
                rest = rest[@intCast(n)..];
            } else if (!sys.wouldBlock()) return error.ClientGone;
        }
    }
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn waitReady(io: std.Io, fd: sys.Socket, events: i16, deadline_ms: i64) bool {
    var fds = [_]sys.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const left = deadline_ms - nowMs(io);
        if (left <= 0) return false;
        const ready = sys.poll(&fds, @intCast(left));
        if (ready > 0) return true;
        if (ready < 0 and !sys.wouldBlock()) return false;
    }
}

/// Returns the request head without its terminating blank line.
fn readHead(io: std.Io, fd: sys.Socket, buf: []u8) error{ Closed, Timeout, HeadTooLarge }![]const u8 {
    const deadline = nowMs(io) + read_deadline_ms;
    var len: usize = 0;
    while (len < buf.len) {
        if (!waitReady(io, fd, sys.POLL.IN, deadline)) return error.Timeout;
        const n = sys.recv(fd, buf[len..]);
        if (n < 0 and sys.wouldBlock()) continue;
        if (n <= 0) return error.Closed;
        const scan_from = len -| 3;
        len += @intCast(n);
        if (std.mem.indexOfPos(u8, buf[0..len], scan_from, "\r\n\r\n")) |end| return buf[0..end];
    }
    return error.HeadTooLarge;
}

/// `std.Io.net` pairs SO_REUSEADDR with SO_REUSEPORT, which would let a second server share the
/// port silently, so the socket is opened directly with SO_REUSEADDR only.
fn openListener(address: BindAddress, port: u16) !sys.Socket {
    const family: c_int = switch (address) {
        .ip4_loopback => sys.AF.INET,
        .ip6_loopback => sys.AF.INET6,
    };
    const fd = sys.openSocket(family, sys.STREAM, 0, .blocking);
    if (fd == sys.no_socket) return error.SocketFailed;
    errdefer sys.close(fd);
    // On Windows the option lets a second server share the port, and a port in TIME_WAIT is free without it.
    if (sys.os != .windows) _ = sys.setOption(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, @as(c_int, 1));
    const rc = switch (address) {
        .ip4_loopback => blk: {
            const sa = sys.loopback(port);
            break :blk sys.bind(fd, @ptrCast(&sa), @sizeOf(sys.sockaddr.in));
        },
        .ip6_loopback => blk: {
            const sa: sys.sockaddr.in6 = .{
                .port = std.mem.nativeToBig(u16, port),
                .flowinfo = 0,
                .addr = @as([15]u8, @splat(0)) ++ [1]u8{1},
                .scope_id = 0,
            };
            break :blk sys.bind(fd, @ptrCast(&sa), @sizeOf(sys.sockaddr.in6));
        },
    };
    if (rc != 0) return if (sys.lastError() == .address_in_use) error.AddressInUse else error.BindFailed;
    if (sys.listen(fd, 64) != 0) return error.ListenFailed;
    return fd;
}

var stopping: std.atomic.Value(bool) = .init(false);
var listener_fd: std.atomic.Value(sys.Socket) = .init(sys.no_socket);

/// shutdown(2) is async-signal-safe. The loop looks at `stopping` at least every `stop_check_ms`,
/// because only Linux wakes a waiting poll when the listener is shut down.
fn onStopSignal(_: posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
    _ = std.c.shutdown(listener_fd.load(.acquire), std.c.SHUT.RDWR);
}

/// Windows has no SIGINT or SIGTERM: Ctrl+C ends the process, and SQLite recovers the state from its log.
fn stopOnSignals() void {
    if (sys.os == .windows) return;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.TERM, &act, null);
    posix.sigaction(.INT, &act, null);
}

pub fn serve(gpa: std.mem.Allocator, io: std.Io, cfg: ServerConfig, log: *std.Io.Writer) !u8 {
    const address = parseBind(cfg.bind) orelse {
        try log.print("zigxng: refusing --bind {s}: serve only listens on loopback (127.0.0.1, localhost, ::1)\n", .{cfg.bind});
        try log.flush();
        return 2;
    };
    const fd = openListener(address, cfg.port) catch |err| {
        try log.print("zigxng: cannot listen on {s} port {d}: {s}\n", .{ cfg.bind, cfg.port, @errorName(err) });
        try log.flush();
        return 1;
    };
    defer sys.close(fd);

    listener_fd.store(fd, .release);
    stopOnSignals();

    var guard_db_opt = guard.openDefault(gpa, io, cfg.state_dir);
    if (guard_db_opt == null) try log.writeAll("zigxng: warning: state DB unavailable, circuit breaker and cache are off\n");
    var server: Server = .{ .gpa = gpa, .io = io, .cfg = cfg, .guard_db = if (guard_db_opt) |*db| db else null };

    try log.print("zigxng: listening on {s} port {d}\n", .{ cfg.bind, cfg.port });
    try log.flush();

    while (!stopping.load(.acquire)) {
        if (server.active.load(.acquire) >= max_connections) {
            pause(io);
            continue;
        }
        if (!waitReady(io, fd, sys.POLL.IN, nowMs(io) + stop_check_ms)) continue;
        const client = sys.accept(fd, .nonblocking);
        if (client == sys.no_socket) {
            // Out of descriptors or memory: retry once other requests have released some.
            if (!sys.wouldBlock()) pause(io);
            continue;
        }
        _ = server.active.fetchAdd(1, .acquire);
        const thread = std.Thread.spawn(.{}, Server.serveConnection, .{ &server, client }) catch {
            _ = server.active.fetchSub(1, .release);
            sys.close(client);
            continue;
        };
        thread.detach();
    }

    const deadline = nowMs(io) + drain_deadline_ms;
    while (server.active.load(.acquire) > 0) {
        // Requests still running use the state on this stack, so leave without unwinding it.
        if (nowMs(io) >= deadline) std.process.exit(0);
        pause(io);
    }
    if (guard_db_opt) |*db| db.close();
    return 0;
}

fn pause(io: std.Io) void {
    std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
}

const test_cfg: ServerConfig = .{ .bind = "127.0.0.1", .port = 1 };

fn testRoute(arena: std.mem.Allocator, target: []const u8) !Route {
    const head = try std.fmt.allocPrint(arena, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:19104\r\nConnection: close", .{target});
    return route(arena, head, test_cfg);
}

test "search target decodes into a SearchRequest" {
    const t = std.testing;
    var arena_owner = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    const babelea = (try testRoute(arena, "/search?format=json&q=zig%20allocators&max_results=5&include_domains=ziglang.org")).search;
    try t.expectEqualStrings("zig allocators", babelea.query);
    try t.expectEqual(@as(usize, 5), babelea.max_results);
    try t.expectEqualStrings("ziglang.org", babelea.include_domains[0]);

    const full = (try testRoute(arena, "/search?q=c%2B%2B+%E7%A8%8E&max_results=999&engines=brave,%20hn,brave&exclude_domains=a.com%2Cb.com&language=ja&time_range=week&no_cache=1&pageno=2")).search;
    try t.expectEqualStrings("c++ 税", full.query);
    try t.expectEqual(@as(usize, 30), full.max_results);
    try t.expectEqualSlices(types.EngineId, &.{ .brave, .hackernews }, full.engines);
    try t.expectEqual(@as(usize, 2), full.exclude_domains.len);
    try t.expectEqualStrings("ja", full.language.?);
    try t.expectEqual(types.TimeRange.week, full.time_range);
    try t.expect(full.no_cache);

    const loose = (try testRoute(arena, "/search?q=a&max_results=-3&language=auto&time_range=")).search;
    try t.expectEqual(@as(usize, 1), loose.max_results);
    try t.expect(loose.language == null);
    try t.expectEqual(types.TimeRange.any, loose.time_range);
}

test "bad targets, hosts and methods map to their status" {
    const t = std.testing;
    var arena_owner = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    try t.expect(try testRoute(arena, "/") == .health);
    try t.expect(try testRoute(arena, "/healthz") == .health);
    for ([_]struct { []const u8, std.http.Status }{
        .{ "/nope", .not_found },
        .{ "/search", .bad_request },
        .{ "/search?q=+", .bad_request },
        .{ "/search?q=%FF", .bad_request },
        .{ "/search?q=a&engines=altavista", .bad_request },
        .{ "/search?q=a&format=html", .bad_request },
        .{ "/search?q=a&time_range=decade", .bad_request },
        .{ "/search?q=a&max_results=many", .bad_request },
    }) |case| try t.expectEqual(case[1], (try testRoute(arena, case[0])).fail.status);

    for ([_]struct { []const u8, std.http.Status }{
        .{ "POST /search?q=a HTTP/1.1\r\nHost: localhost", .method_not_allowed },
        .{ "GET / HTTP/1.1\r\nHost: evil.example", .forbidden },
        .{ "GET / HTTP/1.1\r\nAccept: */*", .forbidden },
        .{ "GET / HTTP/1.1\r\nHost: localhost\r\nHost: evil.example", .forbidden },
        .{ "GET /", .bad_request },
    }) |case| try t.expectEqual(case[1], (try route(arena, case[0], test_cfg)).fail.status);
}

test "only loopback names pass the Host and bind checks" {
    const t = std.testing;
    for ([_][]const u8{ "127.0.0.1", "127.0.0.1:80", "LOCALHOST:19104", "[::1]", "[::1]:1" }) |h| try t.expect(isLoopbackHost(h));
    for ([_][]const u8{ "", "127.0.0.1.evil.com", "localhost.evil.com:80", "localhost:", "localhost:80@evil", "192.168.0.2", "::1" }) |h| try t.expect(!isLoopbackHost(h));
    for ([_][]const u8{ "127.0.0.1", "localhost", "::1" }) |b| try t.expect(parseBind(b) != null);
    for ([_][]const u8{ "0.0.0.0", "::", "192.168.0.2", "" }) |b| try t.expect(parseBind(b) == null);
}

test "an outage is 503 and a genuine no-hit is 200" {
    const t = std.testing;
    const blocked: types.EngineFailure = .{ .engine = .brave, .kind = .blocked, .detail = "" };
    const cooldown: types.EngineFailure = .{ .engine = .startpage, .kind = .cooldown, .detail = "" };
    const no_hit: types.EngineFailure = .{ .engine = .mwmbl, .kind = .empty, .detail = "" };
    const catalog_no_hit: types.EngineFailure = .{ .engine = .doc_catalog, .kind = .empty, .detail = "" };
    for ([_]struct { []const types.EngineId, []const types.EngineFailure, std.http.Status }{
        .{ &.{}, &.{ blocked, cooldown }, .service_unavailable },
        .{ &.{}, &.{ blocked, catalog_no_hit }, .service_unavailable },
        .{ &.{.doc_catalog}, &.{blocked}, .service_unavailable },
        .{ &.{}, &.{ blocked, no_hit }, .ok },
        .{ &.{.wikipedia}, &.{blocked}, .ok },
        .{ &.{}, &.{catalog_no_hit}, .ok },
    }) |case| {
        try t.expectEqual(case[2], searchStatus(.{
            .query = "q",
            .category = .en_general,
            .elapsed_ms = 0,
            .results = &.{},
            .engines_ok = case[0],
            .failures = case[1],
        }));
    }
}

test "replies over a socket, including to an oversized head" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var server: Server = .{ .gpa = t.allocator, .io = threaded.io(), .cfg = test_cfg, .guard_db = null };

    const oversized = "GET / HTTP/1.1\r\nX: " ++ @as([max_head_bytes]u8, @splat('a'));
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 200 ", "\r\n\r\n{\"status\":\"ok\"}\n" },
        .{ "HEAD / HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 200 ", "\r\n\r\n" },
        .{ oversized, "HTTP/1.1 431 ", "16 KiB\"}\n" },
    }) |case| {
        const listener = try sys.listenLoopback(1, .blocking);
        defer sys.close(listener.socket);
        const client = sys.openSocket(sys.AF.INET, sys.STREAM, 0, .blocking);
        defer sys.close(client);
        const address = sys.loopback(listener.port);
        try t.expectEqual(0, sys.connect(client, @ptrCast(&address), @sizeOf(sys.sockaddr.in)));
        const accepted = sys.accept(listener.socket, .nonblocking);
        defer sys.close(accepted);
        try t.expectEqual(@as(isize, @intCast(case[0].len)), sys.send(client, case[0]));
        sys.shutdownSend(client);
        try server.handle(accepted);
        var buf: [1024]u8 = undefined;
        const n = sys.recv(client, &buf);
        try t.expect(n > 0);
        const reply = buf[0..@intCast(n)];
        try t.expect(std.mem.startsWith(u8, reply, case[1]));
        try t.expect(std.mem.endsWith(u8, reply, case[2]));
    }
}
