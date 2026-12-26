//! Native zero-daemon stdio MCP (Model Context Protocol) JSON-RPC 2.0 server (`zigxng mcp`).
//! Exposes `zigxng_search` and `zigxng_list_engines` directly to Claude Code / Gemini CLI / Cursor / Codex
//! with token-budgeted grounding (`max_chars` default 8000) and persistent IP-safe guard state.

const std = @import("std");
const types = @import("types.zig");
const runner = @import("runner.zig");
const output = @import("output.zig");
const guard = @import("guard.zig");

pub const ServerConfig = struct {
    proxy: ?[]const u8 = null,
    github_token: ?[]const u8 = null,
    marginalia_api_key: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    timeout_ms: u31 = 6_000,
};

pub fn serve(gpa: std.mem.Allocator, io: std.Io, cfg: ServerConfig) !u8 {
    var stdin_buf: [32 * 1024]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
    var stdout_buf: [32 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buf);

    // Open persistent GuardDb once for the entire MCP session (zero per-query SQLite open/WAL overhead).
    var guard_db_opt = guard.openDefault(gpa, io, cfg.state_dir);
    defer if (guard_db_opt) |*db| db.close();
    const guard_ptr: ?*guard.GuardDb = if (guard_db_opt) |*db| db else null;

    while (true) {
        const line = stdin_reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Skip oversized malformed line cleanly.
                _ = stdin_reader.interface.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => break,
        } orelse break;

        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        handleMessageWithGuard(gpa, io, cfg, guard_ptr, trimmed, &stdout_writer.interface) catch |err| {
            var js: std.json.Stringify = .{ .writer = &stdout_writer.interface };
            js.beginObject() catch {};
            js.objectField("jsonrpc") catch {};
            js.write("2.0") catch {};
            js.objectField("id") catch {};
            js.write(null) catch {};
            js.objectField("error") catch {};
            js.beginObject() catch {};
            js.objectField("code") catch {};
            js.write(@as(i32, -32603)) catch {};
            js.objectField("message") catch {};
            js.write(@errorName(err)) catch {};
            js.endObject() catch {};
            js.endObject() catch {};
            stdout_writer.interface.writeByte('\n') catch {};
        };
        try stdout_writer.interface.flush();
    }
    return 0;
}

pub fn handleMessage(
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: ServerConfig,
    raw_json: []const u8,
    out: *std.Io.Writer,
) !void {
    return handleMessageWithGuard(gpa, io, cfg, null, raw_json, out);
}

pub fn handleMessageWithGuard(
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: ServerConfig,
    guard_ptr: ?*guard.GuardDb,
    raw_json: []const u8,
    out: *std.Io.Writer,
) !void {
    var arena_owner = std.heap.ArenaAllocator.init(gpa);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, arena, raw_json, .{}) catch {
        try writeRpcError(out, null, -32700, "Parse error");
        return;
    };
    if (parsed.value != .object) {
        try writeRpcError(out, null, -32600, "Invalid Request");
        return;
    }
    const obj = parsed.value.object;
    const id_val = obj.get("id");
    const method_val = obj.get("method") orelse {
        try writeRpcError(out, id_val, -32600, "Missing method");
        return;
    };
    if (method_val != .string) {
        try writeRpcError(out, id_val, -32600, "Method must be string");
        return;
    }
    const method = method_val.string;

    // Notifications (no id) require no response per JSON-RPC 2.0.
    if (id_val == null or std.mem.startsWith(u8, method, "notifications/")) return;

    if (std.mem.eql(u8, method, "initialize")) {
        var proto: []const u8 = "2024-11-05";
        if (obj.get("params")) |p| {
            if (p == .object) {
                if (p.object.get("protocolVersion")) |pv| {
                    if (pv == .string and pv.string.len > 0) proto = pv.string;
                }
            }
        }
        var js: std.json.Stringify = .{ .writer = out };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("id");
        try writeJsonValue(&js, id_val.?);
        try js.objectField("result");
        try js.beginObject();
        try js.objectField("protocolVersion");
        try js.write(proto);
        try js.objectField("capabilities");
        try js.beginObject();
        try js.objectField("tools");
        try js.beginObject();
        try js.endObject();
        try js.endObject();
        try js.objectField("serverInfo");
        try js.beginObject();
        try js.objectField("name");
        try js.write("zigxng");
        try js.objectField("version");
        try js.write("0.2.0");
        try js.endObject();
        try js.endObject();
        try js.endObject();
        try out.writeByte('\n');
        return;
    }

    if (std.mem.eql(u8, method, "ping")) {
        var js: std.json.Stringify = .{ .writer = out };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("id");
        try writeJsonValue(&js, id_val.?);
        try js.objectField("result");
        try js.beginObject();
        try js.endObject();
        try js.endObject();
        try out.writeByte('\n');
        return;
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        const tools_schema =
            "{\"tools\":[" ++
            "{\"name\":\"zigxng_search\",\"description\":\"Zero-Chrome, IP-safe metasearch across 15 hand-tuned engines (Yahoo JP, Bing, Brave, Startpage, Google News RSS, Hacker News, Stack Exchange, arXiv, OpenAlex, Mojeek, Marginalia, GitHub, Wikipedia, DDG, Google) with RRF+lexical reranking and token-budgeted snippets.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Search query\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Maximum ranked results (default 8)\"},\"max_chars\":{\"type\":\"integer\",\"description\":\"Total snippet character budget to prevent LLM context bloat (default 8000, 0=unlimited)\"},\"engines\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional explicit engine names (e.g. google_news, hackernews, stackexchange, arxiv, openalex, startpage, yahoo_jp, bing, brave)\"},\"lang\":{\"type\":\"string\",\"description\":\"Language hint (e.g. ja, en)\"},\"freshness\":{\"type\":\"string\",\"enum\":[\"day\",\"week\",\"month\",\"year\"],\"description\":\"Recency filter\"},\"include_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Restrict results to these domains\"},\"exclude_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Exclude these domains\"}},\"required\":[\"query\"]}}," ++
            "{\"name\":\"zigxng_list_engines\",\"description\":\"List all 15 ZigXNG search engines and their categories.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}" ++
            "]}";
        try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        var js_id: std.json.Stringify = .{ .writer = out };
        try writeJsonValue(&js_id, id_val.?);
        try out.writeAll(",\"result\":");
        try out.writeAll(tools_schema);
        try out.writeAll("}\n");
        return;
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = obj.get("params") orelse {
            try writeRpcError(out, id_val, -32602, "Missing params");
            return;
        };
        if (params_val != .object) {
            try writeRpcError(out, id_val, -32602, "Invalid params");
            return;
        }
        const name_val = params_val.object.get("name") orelse {
            try writeRpcError(out, id_val, -32602, "Missing tool name");
            return;
        };
        if (name_val != .string) {
            try writeRpcError(out, id_val, -32602, "Tool name must be string");
            return;
        }
        const args_obj: ?std.json.ObjectMap = if (params_val.object.get("arguments")) |av|
            (if (av == .object) av.object else null)
        else
            null;

        if (std.mem.eql(u8, name_val.string, "zigxng_list_engines")) {
            var buf: std.Io.Writer.Allocating = .init(arena);
            var js_list: std.json.Stringify = .{ .writer = &buf.writer };
            try js_list.beginArray();
            for (types.all_engines) |eid| {
                try js_list.beginObject();
                try js_list.objectField("engine");
                try js_list.write(eid.name());
                try js_list.objectField("category");
                try js_list.write(eid.category());
                try js_list.endObject();
            }
            try js_list.endArray();
            try writeToolTextResult(out, id_val.?, buf.written(), false);
            return;
        }

        if (std.mem.eql(u8, name_val.string, "zigxng_search")) {
            const aobj = args_obj orelse {
                try writeToolTextResult(out, id_val.?, "Missing arguments.query", true);
                return;
            };
            const q_val = aobj.get("query") orelse {
                try writeToolTextResult(out, id_val.?, "Missing required parameter: query", true);
                return;
            };
            if (q_val != .string or q_val.string.len == 0) {
                try writeToolTextResult(out, id_val.?, "Parameter query must be a non-empty string", true);
                return;
            }

            var req: types.SearchRequest = .{
                .query = q_val.string,
                .max_results = 8,
                .max_chars = 8000,
                .explain = true,
                .timeout_ms = cfg.timeout_ms,
                .proxy = cfg.proxy,
                .github_token = cfg.github_token,
                .marginalia_api_key = cfg.marginalia_api_key,
                .state_dir = cfg.state_dir,
            };

            if (aobj.get("max_results")) |v| {
                if (v == .integer and v.integer > 0) req.max_results = @min(@as(usize, @intCast(v.integer)), 30);
            }
            if (aobj.get("max_chars")) |v| {
                if (v == .integer and v.integer >= 0) req.max_chars = @as(usize, @intCast(v.integer));
            }
            if (aobj.get("lang")) |v| {
                if (v == .string and v.string.len > 0) req.language = v.string;
            }
            if (aobj.get("freshness")) |v| {
                if (v == .string) {
                    if (types.TimeRange.fromStr(v.string)) |tr| req.time_range = tr;
                }
            }
            if (aobj.get("engines")) |v| {
                if (v == .array) {
                    var elist: std.ArrayList(types.EngineId) = .empty;
                    for (v.array.items) |it| {
                        if (it == .string) {
                            if (types.EngineId.fromName(it.string)) |eid| {
                                try elist.append(arena, eid);
                            }
                        }
                    }
                    req.engines = try elist.toOwnedSlice(arena);
                }
            }
            if (aobj.get("include_domains")) |v| {
                if (v == .array) {
                    var dlist: std.ArrayList([]const u8) = .empty;
                    for (v.array.items) |it| {
                        if (it == .string and it.string.len > 0) try dlist.append(arena, it.string);
                    }
                    req.include_domains = try dlist.toOwnedSlice(arena);
                }
            }
            if (aobj.get("exclude_domains")) |v| {
                if (v == .array) {
                    var dlist: std.ArrayList([]const u8) = .empty;
                    for (v.array.items) |it| {
                        if (it == .string and it.string.len > 0) try dlist.append(arena, it.string);
                    }
                    req.exclude_domains = try dlist.toOwnedSlice(arena);
                }
            }

            var res = if (guard_ptr != null)
                try runner.executeSearchWithGuard(gpa, io, req, guard_ptr)
            else
                try runner.executeSearch(gpa, io, req);
            defer res.deinit();

            var payload: std.Io.Writer.Allocating = .init(arena);
            try output.writeResponse(&payload.writer, res.response, .json, true);
            try writeToolTextResult(out, id_val.?, payload.written(), false);
            return;
        }

        try writeRpcError(out, id_val, -32602, "Unknown tool");
        return;
    }

    try writeRpcError(out, id_val, -32601, "Method not found");
}

fn writeToolTextResult(out: *std.Io.Writer, id: std.json.Value, text: []const u8, is_error: bool) !void {
    var js: std.json.Stringify = .{ .writer = out };
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("id");
    try writeJsonValue(&js, id);
    try js.objectField("result");
    try js.beginObject();
    try js.objectField("content");
    try js.beginArray();
    try js.beginObject();
    try js.objectField("type");
    try js.write("text");
    try js.objectField("text");
    try js.write(text);
    try js.endObject();
    try js.endArray();
    if (is_error) {
        try js.objectField("isError");
        try js.write(true);
    }
    try js.endObject();
    try js.endObject();
    try out.writeByte('\n');
}

fn writeRpcError(out: *std.Io.Writer, id: ?std.json.Value, code: i32, msg: []const u8) !void {
    var js: std.json.Stringify = .{ .writer = out };
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("id");
    if (id) |v| try writeJsonValue(&js, v) else try js.write(null);
    try js.objectField("error");
    try js.beginObject();
    try js.objectField("code");
    try js.write(code);
    try js.objectField("message");
    try js.write(msg);
    try js.endObject();
    try js.endObject();
    try out.writeByte('\n');
}

fn writeJsonValue(js: *std.json.Stringify, v: std.json.Value) !void {
    switch (v) {
        .null => try js.write(null),
        .bool => |b| try js.write(b),
        .integer => |n| try js.write(n),
        .float => |f| try js.write(f),
        .string => |s| try js.write(s),
        .number_string => |s| try js.write(s),
        else => try js.write(null),
    }
}

test "MCP initialize, tools/list, and zigxng_list_engines JSON-RPC roundtrip" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    try handleMessage(t.allocator, io, .{}, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}", &out.writer);
    const p1 = try std.json.parseFromSlice(std.json.Value, t.allocator, out.written(), .{});
    defer p1.deinit();
    try t.expectEqualStrings("zigxng", p1.value.object.get("result").?.object.get("serverInfo").?.object.get("name").?.string);

    out.clearRetainingCapacity();
    try handleMessage(t.allocator, io, .{}, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", &out.writer);
    const p2 = try std.json.parseFromSlice(std.json.Value, t.allocator, out.written(), .{});
    defer p2.deinit();
    const tools = p2.value.object.get("result").?.object.get("tools").?.array.items;
    try t.expectEqual(@as(usize, 2), tools.len);

    out.clearRetainingCapacity();
    try handleMessage(t.allocator, io, .{}, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"zigxng_list_engines\",\"arguments\":{}}}", &out.writer);
    const p3 = try std.json.parseFromSlice(std.json.Value, t.allocator, out.written(), .{});
    defer p3.deinit();
    const txt = p3.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    try t.expect(std.mem.indexOf(u8, txt, "startpage") != null);
    try t.expect(std.mem.indexOf(u8, txt, "google_news") != null);
}
