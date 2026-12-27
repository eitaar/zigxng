//! Result links that lead to a page of the search engine first, which then sends the browser on. Brave and Google hide
//! the address of the page behind such a link and show only its host.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");

/// Google answers with a redirect, Brave with a redirect or a page that names the destination.
const sites = [_]struct { engine: types.EngineId, prefix: []const u8, referer: []const u8 }{
    .{ .engine = .brave, .prefix = "https://search.brave.com/go/", .referer = "Referer: https://search.brave.com/" },
    .{ .engine = .google, .prefix = "https://www.google.com/goto?", .referer = "Referer: https://www.google.com/" },
};

/// The engine that made the link. Null for the address of a page.
pub fn engineOf(url: []const u8) ?types.EngineId {
    return for (sites) |site| {
        if (std.mem.startsWith(u8, url, site.prefix)) break site.engine;
    } else null;
}

pub fn isWebUrl(url: []const u8) bool {
    return (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) and
        std.mem.indexOf(u8, url, "search.brave.com") == null and engineOf(url) == null;
}

/// The host in front of a breadcrumb like `https://ziglang.org › documentation › master`.
pub fn hostFromCite(cite: []const u8) ?[]const u8 {
    const after_scheme = if (std.mem.indexOf(u8, cite, "://")) |i| cite[i + 3 ..] else cite;
    const end = std.mem.indexOfAny(u8, after_scheme, " /") orelse after_scheme.len;
    const host = std.mem.trimEnd(u8, after_scheme[0..end], "›");
    return if (std.mem.indexOfScalar(u8, host, '.') != null) host else null;
}

pub const Destination = union(enum) {
    found: []const u8,
    /// The engine answered, but did not say.
    unknown,
    /// The engine wants no more requests.
    refused: types.EngineFailure,
    failed,
};

/// Reads where the link leads.
pub fn destination(arena: std.mem.Allocator, link: []const u8, opts: http.FetchOpts) Destination {
    const site = for (sites) |site| {
        if (std.mem.startsWith(u8, link, site.prefix)) break site;
    } else return .unknown;
    const headers = http.link_headers ++ [_][]const u8{site.referer};
    var local = opts;
    local.follow_redirects = false;
    local.headers = &headers;
    const resp = http.get(arena, link, local) catch return .failed;
    if (resp.status == 429 or resp.status == 403 or std.mem.indexOf(u8, resp.redirect_url, "/sorry/") != null) return .{ .refused = .{
        .engine = site.engine,
        .kind = if (resp.status == 429) .rate_limited else .blocked,
        .detail = "refused to say where a link leads",
        .http_status = resp.status,
        .retry_after_sec = resp.retry_after_sec,
    } };
    if (isWebUrl(resp.redirect_url)) return .{ .found = resp.redirect_url };
    if (resp.status != 200) return .unknown;
    return if (destinationFromPage(arena, resp.body)) |url| .{ .found = url } else .unknown;
}

fn destinationFromPage(arena: std.mem.Allocator, html: []const u8) ?[]const u8 {
    const doc = lexbor.Document.parse(html) catch return null;
    defer doc.deinit();
    const links = lexbor.findSelectors(arena, doc.root(), "a.destination[href]", 1) catch return null;
    if (links.len == 0) return null;
    const href = (links[0].element() orelse return null).attr("href") orelse return null;
    return if (isWebUrl(href)) arena.dupe(u8, href) catch null else null;
}

test "the page behind a Brave link names the destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const page =
        \\<html><body><main><h1>Check this link before continuing</h1>
        \\<p>The link you followed is sending you to <strong class="host">www.postgresql.org</strong>:
        \\<a class="destination svelte-1" href="https://www.postgresql.org/docs/current/sql-vacuum.html">x</a></p></main></body></html>
    ;
    try std.testing.expectEqualStrings("https://www.postgresql.org/docs/current/sql-vacuum.html", destinationFromPage(arena.allocator(), page).?);
    try std.testing.expect(destinationFromPage(arena.allocator(), "<html><a href=\"/\">Return to Brave Search</a></html>") == null);
}
