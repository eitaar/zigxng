//! Engine dispatcher and shared URL-encoding / lexbor text extraction helpers.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const lexbor = @import("../shared/c_lexbor.zig");

pub const google = @import("google.zig");
pub const startpage = @import("startpage.zig");
pub const google_news = @import("google_news.zig");
pub const yahoo_jp = @import("yahoo_jp.zig");
pub const bing = @import("bing.zig");
pub const brave = @import("brave.zig");
pub const mwmbl = @import("mwmbl.zig");
pub const mdn = @import("mdn.zig");
pub const doc_catalog = @import("doc_catalog.zig");
pub const mojeek = @import("mojeek.zig");
pub const marginalia = @import("marginalia.zig");
pub const ddg = @import("ddg.zig");
pub const hackernews = @import("hackernews.zig");
pub const stackexchange = @import("stackexchange.zig");
pub const arxiv = @import("arxiv.zig");
pub const openalex = @import("openalex.zig");
pub const europepmc = @import("europepmc.zig");
pub const dblp = @import("dblp.zig");
pub const egov_laws = @import("egov_laws.zig");
pub const wikipedia = @import("wikipedia.zig");
pub const github = @import("github.zig");
pub const zenn = @import("zenn.zig");
pub const qiita = @import("qiita.zig");

pub fn runEngine(
    arena: std.mem.Allocator,
    engine: types.EngineId,
    req: types.SearchRequest,
    is_japanese: bool,
) !types.EngineOutcome {
    return switch (engine) {
        .google => google.search(arena, req, is_japanese),
        .startpage => startpage.search(arena, req, is_japanese),
        .google_news => google_news.search(arena, req, is_japanese),
        .yahoo_jp => yahoo_jp.search(arena, req),
        .bing => bing.search(arena, req, is_japanese),
        .brave => brave.search(arena, req, is_japanese),
        .mwmbl => mwmbl.search(arena, req),
        .mdn => mdn.search(arena, req, is_japanese),
        .doc_catalog => doc_catalog.search(arena, req),
        .mojeek => mojeek.search(arena, req, is_japanese),
        .marginalia => marginalia.search(arena, req),
        .ddg => ddg.search(arena, req, is_japanese),
        .hackernews => hackernews.search(arena, req),
        .stackexchange => stackexchange.search(arena, req),
        .arxiv => arxiv.search(arena, req),
        .openalex => openalex.search(arena, req),
        .europepmc => europepmc.search(arena, req),
        .dblp => dblp.search(arena, req),
        .egov_laws => egov_laws.search(arena, req),
        .wikipedia => wikipedia.search(arena, req, is_japanese),
        .github => github.search(arena, req),
        .zenn => zenn.search(arena, req),
        .qiita => qiita.search(arena, req),
    };
}

pub fn mapHttpError(engine: types.EngineId, err: http.Error) types.EngineOutcome {
    return .{ .err = .{
        .engine = engine,
        .kind = switch (err) {
            error.Timeout => .timeout,
            else => .network,
        },
        .detail = @errorName(err),
    } };
}

pub fn urlEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len * 2);

    const hex = "0123456789ABCDEF";
    for (input) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~') {
            try out.append(allocator, b);
        } else if (b == ' ') {
            try out.append(allocator, '+');
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[b >> 4]);
            try out.append(allocator, hex[b & 0x0F]);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Collects normalized visible text from a lexbor DOM subtree, collapsing whitespace.
pub fn nodeText(allocator: std.mem.Allocator, root: *lexbor.Node) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try collectText(allocator, root, &out);
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    const dup = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return dup;
}

fn collectText(allocator: std.mem.Allocator, node: *lexbor.Node, out: *std.ArrayList(u8)) !void {
    if (node.type == .element) {
        const tag = node.tag();
        if (tag == .script or tag == .style or tag == .noscript or tag == .svg) return;
    } else if (node.type == .text) {
        const raw = node.data();
        var prev_space = out.items.len == 0 or out.items[out.items.len - 1] == ' ';
        for (raw) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                if (!prev_space) {
                    try out.append(allocator, ' ');
                    prev_space = true;
                }
            } else {
                try out.append(allocator, ch);
                prev_space = false;
            }
        }
        return;
    }
    var cur = node.first_child;
    while (cur) |child| : (cur = child.next) {
        try collectText(allocator, child, out);
    }
}

/// Strips inline HTML tags (e.g. `<span class="searchmatch">`) and decodes basic HTML entities.
pub fn stripHtmlTags(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_tag = false;
    var i: usize = 0;
    while (i < input.len) {
        const ch = input[i];
        if (ch == '<') {
            in_tag = true;
            i += 1;
            continue;
        }
        if (ch == '>') {
            in_tag = false;
            i += 1;
            continue;
        }
        if (in_tag) {
            i += 1;
            continue;
        }
        if (ch == '&') {
            if (std.mem.startsWith(u8, input[i..], "&quot;")) {
                try out.append(allocator, '"');
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, input[i..], "&amp;")) {
                try out.append(allocator, '&');
                i += 5;
                continue;
            } else if (std.mem.startsWith(u8, input[i..], "&lt;")) {
                try out.append(allocator, '<');
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, input[i..], "&gt;")) {
                try out.append(allocator, '>');
                i += 4;
                continue;
            } else if (std.mem.startsWith(u8, input[i..], "&#39;") or std.mem.startsWith(u8, input[i..], "&apos;")) {
                try out.append(allocator, '\'');
                i += if (input[i + 1] == '#') @as(usize, 5) else 6;
                continue;
            }
        }
        try out.append(allocator, ch);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Extracts inner text of the first `<tag ...>...</tag>` occurrence in an XML fragment.
/// Handles `<![CDATA[...]]>` wrappers cleanly.
pub fn xmlTagText(xml: []const u8, tag: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < xml.len) {
        const lt = std.mem.indexOfScalarPos(u8, xml, pos, '<') orelse return null;
        const after_lt = lt + 1;
        if (after_lt + tag.len < xml.len and std.mem.startsWith(u8, xml[after_lt..], tag)) {
            const next_ch = xml[after_lt + tag.len];
            if (next_ch == '>' or next_ch == ' ' or next_ch == '\t' or next_ch == '\n' or next_ch == '\r') {
                const gt = std.mem.indexOfScalarPos(u8, xml, after_lt + tag.len, '>') orelse return null;
                if (gt > after_lt and xml[gt - 1] == '/') {
                    pos = gt + 1;
                    continue;
                }
                const content_start = gt + 1;
                var close_buf: [64]u8 = undefined;
                const close_tag = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
                const close_pos = std.mem.indexOfPos(u8, xml, content_start, close_tag) orelse return null;
                var inner = xml[content_start..close_pos];
                if (std.mem.startsWith(u8, inner, "<![CDATA[") and std.mem.endsWith(u8, inner, "]]>")) {
                    inner = inner[9 .. inner.len - 3];
                }
                return inner;
            }
        }
        pos = after_lt;
    }
    return null;
}

/// Decodes common named HTML/XML entities and numeric (`&#NNN;`, `&#xHHH;`) character references.
pub fn decodeHtmlEntities(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, input, i + 1, ';')) |semi| {
                if (semi - i <= 12) {
                    const ent = input[i + 1 .. semi];
                    if (std.mem.eql(u8, ent, "amp")) {
                        try out.append(allocator, '&');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "lt")) {
                        try out.append(allocator, '<');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "gt")) {
                        try out.append(allocator, '>');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "quot")) {
                        try out.append(allocator, '"');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "apos") or std.mem.eql(u8, ent, "#39") or std.mem.eql(u8, ent, "#x27")) {
                        try out.append(allocator, '\'');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "nbsp")) {
                        try out.append(allocator, ' ');
                        i = semi + 1;
                        continue;
                    } else if (ent.len >= 2 and ent[0] == '#') {
                        const cp_opt: ?u21 = if (ent[1] == 'x' or ent[1] == 'X')
                            std.fmt.parseInt(u21, ent[2..], 16) catch null
                        else
                            std.fmt.parseInt(u21, ent[1..], 10) catch null;
                        if (cp_opt) |cp| {
                            var utf8_buf: [4]u8 = undefined;
                            if (std.unicode.utf8Encode(cp, &utf8_buf)) |n| {
                                try out.appendSlice(allocator, utf8_buf[0..n]);
                                i = semi + 1;
                                continue;
                            } else |_| {}
                        }
                    }
                }
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Collapses runs of ASCII whitespace (spaces, tabs, CR, LF) into single spaces and trims ends.
pub fn collapseWhitespace(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = true;
    for (input) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!prev_space) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            try out.append(allocator, ch);
            prev_space = false;
        }
    }
    const trimmed = std.mem.trimEnd(u8, out.items, " ");
    const dup = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return dup;
}

test "urlEncode and stripHtmlTags" {
    const t = std.testing;
    const enc = try urlEncode(t.allocator, "Zig 0.17 検索");
    defer t.allocator.free(enc);
    try t.expectEqualStrings("Zig+0.17+%E6%A4%9C%E7%B4%A2", enc);

    const stripped = try stripHtmlTags(t.allocator, "<span class=\"searchmatch\">Zig</span> &amp; &quot;Zrawl&quot;");
    defer t.allocator.free(stripped);
    try t.expectEqualStrings("Zig & \"Zrawl\"", stripped);

    const dec = try decodeHtmlEntities(t.allocator, "Verneri &#197;berg &amp; &#x27;Zig&#x27;");
    defer t.allocator.free(dec);
    try t.expectEqualStrings("Verneri Åberg & 'Zig'", dec);
}

test {
    _ = google;
    _ = startpage;
    _ = google_news;
    _ = yahoo_jp;
    _ = bing;
    _ = brave;
    _ = mwmbl;
    _ = mdn;
    _ = doc_catalog;
    _ = mojeek;
    _ = marginalia;
    _ = ddg;
    _ = hackernews;
    _ = stackexchange;
    _ = arxiv;
    _ = openalex;
    _ = europepmc;
    _ = dblp;
    _ = egov_laws;
    _ = wikipedia;
    _ = github;
    _ = zenn;
    _ = qiita;
}
