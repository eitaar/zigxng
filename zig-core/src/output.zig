//! Formatters for SearXNG/RustXNG-compatible JSON, Zrawl-compatible JSONL,
//! `--urls-only` (pipe to `zrawl auto --stdin`), and compact agent text.

const std = @import("std");
const types = @import("types.zig");

pub fn writeResponse(
    writer: *std.Io.Writer,
    resp: types.SearchResponse,
    format: types.OutputFormat,
    explain: bool,
) !void {
    switch (format) {
        .json => try writeJson(writer, resp, explain),
        .jsonl => try writeJsonl(writer, resp, explain),
        .urls => try writeUrls(writer, resp),
        .text => try writeText(writer, resp),
    }
}

fn writeJson(writer: *std.Io.Writer, resp: types.SearchResponse, explain: bool) !void {
    var js: std.json.Stringify = .{ .writer = writer };
    try js.beginObject();

    try js.objectField("query");
    try js.write(resp.query);

    try js.objectField("number_of_results");
    try js.write(resp.results.len);

    try js.objectField("elapsed_ms");
    try js.write(resp.elapsed_ms);

    if (explain) {
        try js.objectField("query_understanding");
        try js.beginObject();
        try js.objectField("category");
        try js.write(resp.category.name());
        try js.objectField("engines_ok");
        try js.beginArray();
        for (resp.engines_ok) |e| try js.write(e.name());
        try js.endArray();
        try js.endObject();
    }

    try js.objectField("results");
    try js.beginArray();
    for (resp.results) |r| {
        try js.beginObject();
        try js.objectField("rank");
        try js.write(r.rank);
        try js.objectField("url");
        try js.write(r.url);
        try js.objectField("title");
        try js.write(r.title);
        try js.objectField("content");
        try js.write(r.content);
        try js.objectField("engine");
        try js.write(r.engine.name());
        try js.objectField("engines");
        try js.beginArray();
        for (r.engines) |e| try js.write(e.name());
        try js.endArray();
        try js.objectField("positions");
        try js.beginArray();
        for (r.positions) |p| try js.write(p);
        try js.endArray();
        try js.objectField("score");
        try js.write(r.score);
        try js.objectField("category");
        try js.write(r.category);
        try js.objectField("domain");
        try js.write(r.domain);
        if (r.published_date) |pd| {
            try js.objectField("publishedDate");
            try js.write(pd);
        }
        try js.endObject();
    }
    try js.endArray();

    // SearXNG/RustXNG-compatible 2-tuple array: [[engine, "kind: detail"], ...]
    try js.objectField("unresponsive_engines");
    try js.beginArray();
    for (resp.failures) |f| {
        try js.beginArray();
        try js.write(f.engine.name());
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s}: {s}", .{ f.kind.label(), f.detail }) catch f.kind.label();
        try js.write(msg);
        try js.endArray();
    }
    try js.endArray();

    try js.endObject();
    try writer.writeByte('\n');
}

fn writeJsonl(writer: *std.Io.Writer, resp: types.SearchResponse, explain: bool) !void {
    for (resp.results) |r| {
        var js: std.json.Stringify = .{ .writer = writer };
        try js.beginObject();
        try js.objectField("type");
        try js.write("result");
        try js.objectField("rank");
        try js.write(r.rank);
        try js.objectField("url");
        try js.write(r.url);
        try js.objectField("title");
        try js.write(r.title);
        try js.objectField("snippet");
        try js.write(r.content);
        try js.objectField("engines");
        try js.beginArray();
        for (r.engines) |e| try js.write(e.name());
        try js.endArray();
        try js.objectField("score");
        try js.write(r.score);
        try js.objectField("domain");
        try js.write(r.domain);
        if (r.published_date) |pd| {
            try js.objectField("published_at");
            try js.write(pd);
        }
        try js.endObject();
        try writer.writeByte('\n');
    }

    if (explain) {
        var js: std.json.Stringify = .{ .writer = writer };
        try js.beginObject();
        try js.objectField("type");
        try js.write("meta");
        try js.objectField("query");
        try js.write(resp.query);
        try js.objectField("category");
        try js.write(resp.category.name());
        try js.objectField("elapsed_ms");
        try js.write(resp.elapsed_ms);
        try js.objectField("engines_ok");
        try js.beginArray();
        for (resp.engines_ok) |e| try js.write(e.name());
        try js.endArray();
        try js.objectField("engines_failed");
        try js.beginArray();
        for (resp.failures) |f| try js.write(.{ .engine = f.engine.name(), .kind = f.kind.label(), .detail = f.detail });
        try js.endArray();
        try js.endObject();
        try writer.writeByte('\n');
    }
}

fn writeUrls(writer: *std.Io.Writer, resp: types.SearchResponse) !void {
    for (resp.results) |r| {
        try writer.writeAll(r.url);
        try writer.writeByte('\n');
    }
}

fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    // Back up past UTF-8 continuation bytes (0b10xxxxxx).
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

fn writeText(writer: *std.Io.Writer, resp: types.SearchResponse) !void {
    for (resp.results) |r| {
        try writer.print("{d}. {s}\n   {s}\n", .{ r.rank, r.title, r.url });
        if (r.content.len > 0) {
            const snippet = truncateUtf8(r.content, 220);
            try writer.print("   {s}\n", .{snippet});
        }
    }
}

test "writes valid SearXNG-compatible JSON" {
    const t = std.testing;
    var alloc_writer: std.Io.Writer.Allocating = .init(t.allocator);
    defer alloc_writer.deinit();

    const engs = [_]types.EngineId{.yahoo_jp};
    const pos = [_]usize{1};
    const items = [_]types.RankedResult{.{
        .rank = 1,
        .url = "https://www.nta.go.jp/taxes/1120.htm",
        .title = "医療費控除",
        .content = "国税庁の案内",
        .engine = .yahoo_jp,
        .engines = &engs,
        .positions = &pos,
        .score = 0.02,
        .category = "general",
        .domain = "www.nta.go.jp",
    }};

    try writeResponse(&alloc_writer.writer, .{
        .query = "医療費控除",
        .category = .ja_general,
        .elapsed_ms = 123,
        .results = &items,
        .engines_ok = &engs,
        .failures = &.{},
    }, .json, true);

    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, alloc_writer.written(), .{});
    defer parsed.deinit();
    try t.expectEqualStrings("医療費控除", parsed.value.object.get("query").?.string);
}

test "the JSONL summary names the engines that failed" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeResponse(&out.writer, .{
        .query = "q",
        .category = .en_general,
        .elapsed_ms = 1,
        .results = &.{},
        .engines_ok = &.{},
        .failures = &.{.{ .engine = .brave, .kind = .blocked, .detail = "HTTP 403" }},
    }, .jsonl, true);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"engines_failed\":[{\"engine\":\"brave\",\"kind\":\"blocked\",\"detail\":\"HTTP 403\"}]") != null);
}
