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
pub const relay = @import("relay.zig");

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

/// Reported for an engine that was still busy when the search had enough results.
pub const stopped_detail = "stopped: the other engines had answered";

pub fn mapHttpError(engine: types.EngineId, err: http.Error) types.EngineOutcome {
    return .{ .err = .{
        .engine = engine,
        .kind = switch (err) {
            error.Timeout, error.Stopped => .timeout,
            else => .network,
        },
        .detail = if (err == error.Stopped) stopped_detail else @errorName(err),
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

/// Removes inline HTML tags (e.g. `<span class="searchmatch">`) and decodes character references.
pub fn stripHtmlTags(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        // A bare `<`, as in `a < b`, is text.
        const opens_tag = input[i] == '<' and i + 1 < input.len and
            (std.ascii.isAlphabetic(input[i + 1]) or input[i + 1] == '/' or input[i + 1] == '!');
        if (opens_tag) {
            i = (std.mem.indexOfScalarPos(u8, input, i, '>') orelse break) + 1;
            continue;
        }
        try text.append(allocator, input[i]);
        i += 1;
    }
    return decodeHtmlEntities(allocator, text.items);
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

const named_entities = std.StaticStringMap([]const u8).initComptime(.{
    .{ "amp", "&" },  .{ "lt", "<" },   .{ "gt", ">" },   .{ "quot", "\"" },  .{ "apos", "'" },
    .{ "nbsp", " " }, .{ "ensp", " " }, .{ "emsp", " " }, .{ "thinsp", " " },
    .{ "middot", "·" },
    .{ "hellip", "…" },
    .{ "mdash", "—" },
    .{ "ndash", "–" },
    .{ "lsquo", "‘" },
    .{ "rsquo", "’" },
    .{ "ldquo", "“" },
    .{ "rdquo", "”" },
    .{ "laquo", "«" },
    .{ "raquo", "»" },
    .{ "lsaquo", "‹" },
    .{ "rsaquo", "›" },
    .{ "bull", "•" },
    .{ "copy", "©" },
    .{ "reg", "®" },
    .{ "trade", "™" },
    .{ "times", "×" },
    .{ "divide", "÷" },
    .{ "plusmn", "±" },
    .{ "deg", "°" },
    .{ "sect", "§" },
    .{ "para", "¶" },
    .{ "euro", "€" },
    .{ "pound", "£" },
    .{ "yen", "¥" },
    .{ "cent", "¢" },
    .{ "rarr", "→" },
    .{ "larr", "←" },
    .{ "uarr", "↑" },
    .{ "darr", "↓" },
    .{ "le", "≤" },
    .{ "ge", "≥" },
    .{ "ne", "≠" },
    .{ "infin", "∞" },
    .{ "frac12", "½" },
    .{ "eacute", "é" },
    .{ "egrave", "è" },
    .{ "agrave", "à" },
    .{ "aacute", "á" },
    .{ "uuml", "ü" },
    .{ "ouml", "ö" },
    .{ "auml", "ä" },
    .{ "szlig", "ß" },
    .{ "ccedil", "ç" },
    .{ "ntilde", "ñ" },
    .{ "oacute", "ó" },
    .{ "iacute", "í" },
    .{ "uacute", "ú" },
    .{ "shy", "" },   .{ "zwnj", "" },  .{ "zwj", "" },
});

/// Decodes the named references that search results use, and all numeric ones (`&#NNN;`, `&#xHHH;`).
/// Anything else stays as it is.
pub fn decodeHtmlEntities(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '&') {
            const semi = std.mem.indexOfScalarPos(u8, input[0..@min(input.len, i + 13)], i + 1, ';');
            if (semi) |end| {
                var buf: [4]u8 = undefined;
                if (named_entities.get(input[i + 1 .. end]) orelse numericEntity(input[i + 1 .. end], &buf)) |text| {
                    try out.appendSlice(allocator, text);
                    i = end + 1;
                    continue;
                }
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn numericEntity(entity: []const u8, buf: *[4]u8) ?[]const u8 {
    if (entity.len < 2 or entity[0] != '#') return null;
    const hex = entity[1] == 'x' or entity[1] == 'X';
    const code = std.fmt.parseInt(u21, entity[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
    if (code < 0x20) return null;
    const n = std.unicode.utf8Encode(code, buf) catch return null;
    return buf[0..n];
}

pub const truncateUtf8 = @import("../text.zig").truncateUtf8;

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

    const cases = [_][2][]const u8{
        .{ "a &middot; b&hellip; <b>c</b>", "a · b… c" },
        .{ "x < y and y > z", "x < y and y > z" },
        .{ "&lt;b&gt; stays text", "<b> stays text" },
        .{ "AT&T; R&D &unknown; &#0;", "AT&T; R&D &unknown; &#0;" },
    };
    for (cases) |case| {
        const got = try stripHtmlTags(t.allocator, case[0]);
        defer t.allocator.free(got);
        try t.expectEqualStrings(case[1], got);
    }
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
