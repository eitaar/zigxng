//! Minimal libcurl-impersonate HTTP client for ZigXNG search engines (Layer 1 & Layer 2).
//! - Looks like Chrome 154, Firefox 160 or Safari 27 to the engines that serve pages for browsers.
//! - Captures `Retry-After` (seconds) and `Set-Cookie` response headers for `guard.zig`.
//! - Supports per-engine Cookie Jar injection (`cookie_header`).

const std = @import("std");
const c = @import("shared/c_curl.zig");
const types = @import("types.zig");

const OPT_USERAGENT: c.Option = 10018;
const OPT_POSTFIELDS: c.Option = 10015;
const OPT_COOKIE: c.Option = 10022;
const OPT_HTTPHEADER: c.Option = 10023;
const OPT_HEADERDATA: c.Option = 10029;
const OPT_POSTFIELDSIZE: c.Option = 60;
const OPT_HTTP_VERSION: c.Option = 84;
const OPT_TCP_NODELAY: c.Option = 121;
const OPT_HEADERFUNCTION: c.Option = 20079;
const HTTP_VERSION_1_1: c_long = 2;
const INFO_REDIRECT_URL: c.Info = 0x100000 + 31;
const HeaderList = extern struct { data: [*:0]const u8, next: ?*const HeaderList };

// The multi interface runs one transfer and wakes up often enough to notice the deadline.
// It also owns the open connections and the TLS sessions, so keeping it is what makes a later request reuse them.
const Multi = opaque {};
const MultiMsg = extern struct { msg: c_int, handle: ?*c.CURL, data: extern union { whatever: ?*anyopaque, result: c.Code } };
extern "c" fn curl_multi_init() ?*Multi;
extern "c" fn curl_multi_cleanup(multi: *Multi) c_int;
extern "c" fn curl_multi_add_handle(multi: *Multi, easy: *c.CURL) c_int;
extern "c" fn curl_multi_remove_handle(multi: *Multi, easy: *c.CURL) c_int;
extern "c" fn curl_multi_perform(multi: *Multi, running: *c_int) c_int;
extern "c" fn curl_multi_poll(multi: *Multi, extra: ?*anyopaque, extra_n: c_uint, timeout_ms: c_int, ready: ?*c_int) c_int;
extern "c" fn curl_multi_info_read(multi: *Multi, left: *c_int) ?*const MultiMsg;

pub const HttpResponse = struct {
    status: u16,
    final_url: []u8,
    /// `Location` of a redirect that was not followed. Empty otherwise.
    redirect_url: []u8 = &.{},
    body: []u8,
    elapsed_ms: u64,
    retry_after_sec: i64 = 0,
    set_cookies: [][]u8 = &.{},

    pub fn deinit(self: *HttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.final_url);
        allocator.free(self.redirect_url);
        allocator.free(self.body);
        for (self.set_cookies) |sc| {
            std.crypto.secureZero(u8, sc);
            allocator.free(sc);
        }
        if (self.set_cookies.len > 0) allocator.free(self.set_cookies);
    }
};

/// Public APIs ask clients to name themselves. Search pages get the User-Agent of Chrome instead.
pub const api_user_agent = "ZigXNG/" ++ types.version ++ " (self-hosted metasearch)";

/// Chrome's other headers describe an address typed by hand. A request that carries a `Referer` of the same site was
/// a click there, and must say so.
pub const link_headers = [_][]const u8{"Sec-Fetch-Site: same-origin"};

pub const FetchOpts = struct {
    timeout_ms: u31 = 12_000,
    /// The transfer is dropped when this passes, whatever `timeout_ms` says.
    deadline: ?*const types.Deadline = null,
    proxy: ?[]const u8 = null,
    /// When set, overrides the impersonated User-Agent (e.g. for Wikimedia / GitHub APIs).
    user_agent: ?[]const u8 = null,
    /// Optional `name=val; name2=val2` Cookie header from `guard.zig` Cookie Jar / clearance.
    cookie_header: ?[]const u8 = null,
    /// Additional `Name: Value` header lines.
    headers: []const []const u8 = &.{},
    /// The browser to look like. Null for public APIs.
    identity: ?types.Identity = .chrome,
    /// Force HTTP/1.1 (e.g., Startpage drops Anubis PoW difficulty from 6 to 4 on HTTP/1.1).
    http1_only: bool = false,
    /// Optional POST body (`application/x-www-form-urlencoded` etc.). When non-null, sends POST.
    post_body: ?[]const u8 = null,
    /// Follow HTTP 3xx redirects (set false for PoW pass-challenge calls that return cookies on 302).
    follow_redirects: bool = true,
    max_body_bytes: usize = 2 * 1024 * 1024,
};

pub const Error = error{
    OutOfMemory,
    CurlInit,
    Timeout,
    /// The deadline of the search passed first.
    Stopped,
    Network,
    BodyTooLarge,
    UnsafeUrl,
};

/// Rejects non-HTTP(S) schemes, userinfo tricks, localhost, `.local`/`.internal`,
/// and private/loopback/link-local/metadata IP literals (SSRF defense).
pub fn isSafePublicUrl(url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;

    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0) return false;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;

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

    if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host = host[0..colon];
    }
    if (host.len == 0) return false;

    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.endsWithIgnoreCase(host, ".localhost") or
        std.ascii.endsWithIgnoreCase(host, ".local") or
        std.ascii.endsWithIgnoreCase(host, ".internal"))
    {
        return false;
    }

    // Parse dotted IPv4 literal if present and block private/loopback/link-local/0.0.0.0 ranges.
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var is_ipv4 = true;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |part| {
        if (count >= 4 or part.len == 0) {
            is_ipv4 = false;
            break;
        }
        const v = std.fmt.parseInt(u8, part, 10) catch {
            is_ipv4 = false;
            break;
        };
        octets[count] = v;
        count += 1;
    }
    if (is_ipv4 and count == 4) {
        const a = octets[0];
        const b = octets[1];
        if (a == 0 or a == 10 or a == 127) return false;
        if (a == 169 and b == 254) return false; // Link-local / cloud metadata (169.254.169.254)
        if (a == 172 and b >= 16 and b <= 31) return false;
        if (a == 192 and b == 168) return false;
        if (a == 100 and b >= 64 and b <= 127) return false; // CGNAT 100.64.0.0/10
    }
    return true;
}

const WriteCtx = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    max_bytes: usize,
    overflow: bool = false,
    oom: bool = false,
};

const HeaderCtx = struct {
    allocator: std.mem.Allocator,
    retry_after_sec: i64 = 0,
    set_cookies: std.ArrayList([]u8) = .empty,

    fn deinit(self: *HeaderCtx) void {
        for (self.set_cookies.items) |sc| {
            std.crypto.secureZero(u8, sc);
            self.allocator.free(sc);
        }
        self.set_cookies.deinit(self.allocator);
    }
};

fn writeCallback(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *WriteCtx = @ptrCast(@alignCast(userdata.?));
    const total = size * nmemb;
    if (ctx.buf.items.len + total > ctx.max_bytes) {
        ctx.overflow = true;
        return 0;
    }
    ctx.buf.appendSlice(ctx.allocator, ptr[0..total]) catch {
        ctx.oom = true;
        return 0;
    };
    return total;
}

fn headerCallback(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *HeaderCtx = @ptrCast(@alignCast(userdata.?));
    const total = size * nmemb;
    const line = std.mem.trim(u8, ptr[0..total], " \t\r\n");
    if (line.len == 0) return total;

    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return total;
    const name = std.mem.trim(u8, line[0..colon], " \t");
    const val = std.mem.trim(u8, line[colon + 1 ..], " \t");

    if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
        if (std.fmt.parseInt(i64, val, 10)) |secs| {
            if (secs > 0) ctx.retry_after_sec = secs;
        } else |_| {}
    } else if (std.ascii.eqlIgnoreCase(name, "set-cookie") and val.len > 0 and ctx.set_cookies.items.len < 32) {
        if (ctx.allocator.dupe(u8, val)) |dup| {
            ctx.set_cookies.append(ctx.allocator, dup) catch ctx.allocator.free(dup);
        } else |_| {}
    }
    return total;
}

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try allocator.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// Connections that wait for the next request to the same site. A browser asks one site over one connection; opening
/// a new one for every request is slower and looks like a script.
const pool = struct {
    const Entry = struct { key: u64, multi: *Multi };

    var mutex: std.atomic.Mutex = .unlocked;
    var entries: [16]Entry = undefined;
    var len: usize = 0;

    /// Held for a few instructions only.
    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Requests that would not look alike to the site never share a connection.
    fn keyFor(url: []const u8, opts: FetchOpts) u64 {
        const host_at = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
        const end = std.mem.indexOfAnyPos(u8, url, host_at, "/?#") orelse url.len;
        var hash: std.hash.Wyhash = .init(0);
        hash.update(url[0..end]);
        hash.update(&.{ 0, @intFromBool(opts.http1_only), if (opts.identity) |identity| @backingInt(identity) else 0xff });
        hash.update(opts.proxy orelse "");
        return hash.final();
    }

    fn take(key: u64) ?*Multi {
        lock();
        defer mutex.unlock();
        var i = len;
        while (i > 0) {
            i -= 1;
            if (entries[i].key == key) return removeAt(i);
        }
        return null;
    }

    fn give(key: u64, multi: *Multi) void {
        const oldest = blk: {
            lock();
            defer mutex.unlock();
            const evicted = if (len == entries.len) removeAt(0) else null;
            entries[len] = .{ .key = key, .multi = multi };
            len += 1;
            break :blk evicted;
        };
        if (oldest) |old| _ = curl_multi_cleanup(old);
    }

    /// Closes every waiting connection of the site.
    fn forget(key: u64) void {
        while (take(key)) |multi| _ = curl_multi_cleanup(multi);
    }

    fn removeAt(i: usize) *Multi {
        const multi = entries[i].multi;
        std.mem.copyForwards(Entry, entries[i .. len - 1], entries[i + 1 .. len]);
        len -= 1;
        return multi;
    }
};

fn perform(multi: *Multi, handle: *c.CURL, deadline: ?*const types.Deadline) Error!c.Code {
    if (curl_multi_add_handle(multi, handle) != 0) return error.CurlInit;
    defer _ = curl_multi_remove_handle(multi, handle);

    var running: c_int = 1;
    while (true) {
        if (curl_multi_perform(multi, &running) != 0) return error.Network;
        if (running == 0) break;
        var wait_ms: i64 = 1_000;
        if (deadline) |d| {
            const left = d.leftMs();
            if (left <= 0) return error.Stopped;
            // Another engine can bring the deadline forward, so look again soon.
            wait_ms = @min(left, 25);
        }
        _ = curl_multi_poll(multi, null, 0, @intCast(wait_ms), null);
    }
    var queued: c_int = 0;
    const message = curl_multi_info_read(multi, &queued) orelse return error.Network;
    return message.data.result;
}

/// The newest of each browser in libcurl-impersonate, with the headers that browser sends.
fn profileOf(identity: types.Identity) [:0]const u8 {
    return switch (identity) {
        .chrome => "chrome154:yes",
        .firefox => "firefox160:yes",
        .safari => "safari270:yes",
    };
}

/// A site that refused, or asked for proof, gets a new connection next time.
fn isRefusal(status: c_long) bool {
    return status == 429 or status == 403 or status == 202;
}

pub fn get(allocator: std.mem.Allocator, url: []const u8, opts: FetchOpts) Error!HttpResponse {
    if (!isSafePublicUrl(url)) return error.UnsafeUrl;
    return fetch(allocator, url, opts);
}

fn fetch(allocator: std.mem.Allocator, url: []const u8, opts: FetchOpts) Error!HttpResponse {
    const key = pool.keyFor(url, opts);
    const multi = pool.take(key) orelse curl_multi_init() orelse return error.CurlInit;
    var reusable = false;
    defer if (reusable) pool.give(key, multi) else {
        _ = curl_multi_cleanup(multi);
    };

    const handle = c.curl_easy_init() orelse return error.CurlInit;
    defer c.curl_easy_cleanup(handle);

    if (opts.identity) |identity| {
        _ = c.curl_easy_setopt(handle, c.OPT_IMPERSONATE, profileOf(identity).ptr);
    }

    const url_z = try dupeZ(allocator, url);
    defer allocator.free(url_z);

    _ = c.curl_easy_setopt(handle, c.OPT_URL, url_z.ptr);
    _ = c.curl_easy_setopt(handle, c.OPT_NOSIGNAL, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, OPT_TCP_NODELAY, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, c.OPT_FOLLOWLOCATION, @as(c_long, if (opts.follow_redirects) 1 else 0));
    _ = c.curl_easy_setopt(handle, c.OPT_MAXREDIRS, @as(c_long, 5));
    if (opts.http1_only) {
        _ = c.curl_easy_setopt(handle, OPT_HTTP_VERSION, HTTP_VERSION_1_1);
    }
    if (opts.post_body) |body| {
        _ = c.curl_easy_setopt(handle, OPT_POSTFIELDS, body.ptr);
        _ = c.curl_easy_setopt(handle, OPT_POSTFIELDSIZE, @as(c_long, @intCast(body.len)));
    }
    _ = c.curl_easy_setopt(handle, c.OPT_ACCEPT_ENCODING, @as([*:0]const u8, ""));
    _ = c.curl_easy_setopt(handle, c.OPT_TIMEOUT_MS, @as(c_long, opts.timeout_ms));
    _ = c.curl_easy_setopt(handle, c.OPT_CONNECTTIMEOUT_MS, @as(c_long, @min(opts.timeout_ms, 2_500)));
    _ = c.curl_easy_setopt(handle, c.OPT_PROTOCOLS_STR, @as([*:0]const u8, "http,https"));
    _ = c.curl_easy_setopt(handle, c.OPT_REDIR_PROTOCOLS_STR, @as([*:0]const u8, "http,https"));

    var proxy_z: ?[:0]u8 = null;
    defer if (proxy_z) |p| allocator.free(p);
    if (opts.proxy) |p| {
        proxy_z = try dupeZ(allocator, p);
        _ = c.curl_easy_setopt(handle, c.OPT_PROXY, proxy_z.?.ptr);
    }

    var ua_z: ?[:0]u8 = null;
    defer if (ua_z) |u| allocator.free(u);
    if (opts.user_agent) |ua| {
        ua_z = try dupeZ(allocator, ua);
        _ = c.curl_easy_setopt(handle, OPT_USERAGENT, ua_z.?.ptr);
    }

    var cookie_z: ?[:0]u8 = null;
    defer if (cookie_z) |ck| {
        std.crypto.secureZero(u8, ck);
        allocator.free(ck);
    };
    if (opts.cookie_header) |ck| {
        if (ck.len > 0) {
            cookie_z = try dupeZ(allocator, ck);
            _ = c.curl_easy_setopt(handle, OPT_COOKIE, cookie_z.?.ptr);
        }
    }

    var header_z_list: std.ArrayList([:0]u8) = .empty;
    defer {
        for (header_z_list.items) |h| allocator.free(h);
        header_z_list.deinit(allocator);
    }
    var header_nodes: std.ArrayList(HeaderList) = .empty;
    defer header_nodes.deinit(allocator);

    if (opts.headers.len > 0) {
        try header_nodes.ensureTotalCapacity(allocator, opts.headers.len);
        for (opts.headers) |h| {
            const hz = try dupeZ(allocator, h);
            try header_z_list.append(allocator, hz);
            header_nodes.appendAssumeCapacity(.{ .data = hz.ptr, .next = null });
        }
        var idx: usize = 0;
        while (idx + 1 < header_nodes.items.len) : (idx += 1) {
            header_nodes.items[idx].next = &header_nodes.items[idx + 1];
        }
        _ = c.curl_easy_setopt(handle, OPT_HTTPHEADER, &header_nodes.items[0]);
    }

    var wctx: WriteCtx = .{
        .allocator = allocator,
        .max_bytes = opts.max_body_bytes,
    };
    errdefer wctx.buf.deinit(allocator);
    try wctx.buf.ensureTotalCapacity(allocator, @min(opts.max_body_bytes, 8 * 1024));

    var hctx: HeaderCtx = .{ .allocator = allocator };
    errdefer hctx.deinit();

    _ = c.curl_easy_setopt(handle, c.OPT_WRITEFUNCTION, &writeCallback);
    _ = c.curl_easy_setopt(handle, c.OPT_WRITEDATA, @as(*anyopaque, @ptrCast(&wctx)));
    _ = c.curl_easy_setopt(handle, OPT_HEADERFUNCTION, &headerCallback);
    _ = c.curl_easy_setopt(handle, OPT_HEADERDATA, @as(*anyopaque, @ptrCast(&hctx)));

    const code = try perform(multi, handle, opts.deadline);
    if (wctx.oom) return error.OutOfMemory;
    if (wctx.overflow) return error.BodyTooLarge;
    if (code != c.E_OK) {
        if (code == c.E_OPERATION_TIMEDOUT) return error.Timeout;
        return error.Network;
    }

    var resp_code: c_long = 0;
    _ = c.curl_easy_getinfo(handle, c.INFO_RESPONSE_CODE, &resp_code);
    reusable = !isRefusal(resp_code);
    if (!reusable) pool.forget(key);

    var total_us: i64 = 0;
    _ = c.curl_easy_getinfo(handle, c.INFO_TOTAL_TIME_T, &total_us);

    var eff_ptr: ?[*:0]const u8 = null;
    _ = c.curl_easy_getinfo(handle, c.INFO_EFFECTIVE_URL, &eff_ptr);
    const eff_slice = if (eff_ptr) |p| std.mem.span(p) else url;
    const final_url = try allocator.dupe(u8, eff_slice);
    errdefer allocator.free(final_url);

    var redirect_ptr: ?[*:0]const u8 = null;
    _ = c.curl_easy_getinfo(handle, INFO_REDIRECT_URL, &redirect_ptr);
    const redirect_url = try allocator.dupe(u8, if (redirect_ptr) |p| std.mem.span(p) else "");
    errdefer allocator.free(redirect_url);

    return .{
        .status = @intCast(@max(resp_code, 0)),
        .final_url = final_url,
        .redirect_url = redirect_url,
        .body = try wctx.buf.toOwnedSlice(allocator),
        .elapsed_ms = @intCast(@max(@divTrunc(total_us, 1000), 0)),
        .retry_after_sec = hctx.retry_after_sec,
        .set_cookies = try hctx.set_cookies.toOwnedSlice(allocator),
    };
}

/// Answers on 127.0.0.1 and counts the connections it accepted.
const TestSite = struct {
    const linux = std.os.linux;

    fd: i32,
    port: u16,
    accepted: usize = 0,
    /// The request text of the last answer.
    seen: [4096]u8 = undefined,
    seen_len: usize = 0,

    fn open() !TestSite {
        const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.bind(fd, @ptrCast(&address), len)) != .SUCCESS) return error.Bind;
        if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.Listen;
        _ = linux.getsockname(fd, @ptrCast(&address), &len);
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, address.port) };
    }

    /// Answers `count` requests, one after the other. `/429` is refused.
    fn serve(self: *TestSite, count: usize) void {
        var left = count;
        while (left > 0) {
            const conn: i32 = @intCast(linux.accept4(self.fd, null, null, linux.SOCK.CLOEXEC));
            defer _ = linux.close(conn);
            self.accepted += 1;
            while (left > 0) {
                const n = linux.read(conn, &self.seen, self.seen.len);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
                self.seen_len = n;
                const answer = if (std.mem.indexOf(u8, self.seen[0..n], "/429") != null)
                    "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 2\r\n\r\nno"
                else
                    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
                _ = linux.write(conn, answer.ptr, answer.len);
                left -= 1;
            }
        }
    }

    fn get(self: *TestSite, path: []const u8, opts: FetchOpts) !u16 {
        var buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}{s}", .{ self.port, path });
        var resp = try fetch(std.testing.allocator, url, opts);
        defer resp.deinit(std.testing.allocator);
        return resp.status;
    }
};

test "requests to one site share a connection until it refuses" {
    const t = std.testing;
    var site: TestSite = try .open();
    defer _ = TestSite.linux.close(site.fd);
    const thread = try std.Thread.spawn(.{}, TestSite.serve, .{ &site, 5 });

    var deadline: types.Deadline = .{};
    try t.expectEqual(200, try site.get("/a", .{}));
    try t.expectEqual(200, try site.get("/b", .{ .deadline = &deadline, .post_body = "q=zig" }));
    // Nothing of the POST before it is left behind.
    try t.expectEqual(200, try site.get("/c", .{}));
    try t.expect(std.mem.startsWith(u8, site.seen[0..site.seen_len], "GET /c "));
    try t.expectEqual(1, site.accepted);

    try t.expectEqual(429, try site.get("/429", .{}));
    try t.expectEqual(1, site.accepted);
    try t.expectEqual(200, try site.get("/d", .{}));
    try t.expectEqual(2, site.accepted);
    thread.join();
}

test "a header line replaces the one Chrome sends for a typed address" {
    const t = std.testing;
    var site: TestSite = try .open();
    defer _ = TestSite.linux.close(site.fd);
    const thread = try std.Thread.spawn(.{}, TestSite.serve, .{ &site, 1 });
    _ = try site.get("/", .{ .http1_only = true, .headers = &(link_headers ++ .{"Referer: https://example.org/"}) });
    thread.join();
    const seen = site.seen[0..site.seen_len];
    try t.expect(std.ascii.findIgnoreCase(seen, "sec-fetch-site: same-origin") != null);
    try t.expect(std.ascii.findIgnoreCase(seen, "sec-fetch-site: none") == null);
    try t.expectEqual(1, std.mem.count(u8, seen, "Sec-Fetch-Mode: navigate") + std.mem.count(u8, seen, "sec-fetch-mode: navigate"));
}

test "each identity sends its own User-Agent over its own connection" {
    const t = std.testing;
    var site: TestSite = try .open();
    defer _ = TestSite.linux.close(site.fd);
    const thread = try std.Thread.spawn(.{}, TestSite.serve, .{ &site, 3 });
    for ([_]types.Identity{ .chrome, .firefox, .safari }, [_][]const u8{ "Chrome/154", "Firefox/160", "Version/27" }) |identity, mark| {
        // A refusal closes the connection, and the test site serves one at a time.
        try t.expectEqual(429, try site.get("/429", .{ .identity = identity }));
        try t.expect(std.mem.indexOf(u8, site.seen[0..site.seen_len], mark) != null);
    }
    try t.expectEqual(3, site.accepted);
    thread.join();
}
