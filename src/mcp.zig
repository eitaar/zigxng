//! Native zero-daemon stdio MCP (Model Context Protocol) JSON-RPC 2.0 server (`zigxng mcp`).
//! Exposes `zigxng_search` and `zigxng_list_engines` directly to Claude Code / Gemini CLI / Cursor / Codex
//! with token-budgeted grounding (`max_chars` default 8000) and persistent IP-safe guard state.

const std = @import("std");
const types = @import("types.zig");
const runner = @import("runner.zig");
const output = @import("output.zig");
const guard = @import("guard.zig");

const engine_count = std.fmt.comptimePrint("{d}", .{types.all_engines.len});
const engine_names = blk: {
    var names: []const u8 = "";
    for (types.all_engines, 0..) |eid, i| names = names ++ (if (i == 0) "" else ", ") ++ eid.name();
    break :blk names;
};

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
        try js.write(types.version);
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
            "{\"name\":\"zigxng_search\",\"description\":\"Zero-Chrome, IP-safe metasearch across " ++ engine_count ++ " hand-tuned engines (" ++ engine_names ++ ") with RRF+lexical reranking and token-budgeted snippets.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Search query\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Maximum ranked results (default 8)\"},\"max_chars\":{\"type\":\"integer\",\"description\":\"Total snippet character budget to prevent LLM context bloat (default 8000, 0=unlimited)\"},\"engines\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional explicit engine names from the list in the tool description. An unknown name is an error.\"},\"lang\":{\"type\":\"string\",\"description\":\"Language hint (e.g. ja, en)\"},\"freshness\":{\"type\":\"string\",\"enum\":[\"day\",\"week\",\"month\",\"year\"],\"description\":\"Recency filter\"},\"include_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Restrict results to these domains\"},\"exclude_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Exclude these domains\"}},\"required\":[\"query\"]}}," ++
            "{\"name\":\"zigxng_list_engines\",\"description\":\"List all " ++ engine_count ++ " ZigXNG search engines and their categories.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}" ++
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
                if (v != .null) {
                    const parsed_range = if (v == .string) types.TimeRange.fromStr(v.string) else null;
                    req.time_range = parsed_range orelse {
                        try writeBadValue(arena, out, id_val.?, "freshness", v, "day, week, month, year");
                        return;
                    };
                }
            }
            if (aobj.get("engines")) |v| {
                if (v != .null) {
                    if (v != .array) {
                        try writeBadValue(arena, out, id_val.?, "engines", v, "an array of: " ++ engine_names);
                        return;
                    }
                    const elist = try arena.alloc(types.EngineId, v.array.items.len);
                    for (v.array.items, elist) |it, *slot| {
                        const eid = if (it == .string) types.EngineId.fromName(it.string) else null;
                        slot.* = eid orelse {
                            try writeBadValue(arena, out, id_val.?, "engines", it, engine_names);
                            return;
                        };
                    }
                    req.engines = elist;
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
            try writeToolTextResult(out, id_val.?, payload.written(), searchFailed(res.response));
            return;
        }

        try writeRpcError(out, id_val, -32602, "Unknown tool");
        return;
    }

    try writeRpcError(out, id_val, -32601, "Method not found");
}

/// Zero results count as an answer only when every engine that failed did so with `empty`.
fn searchFailed(response: types.SearchResponse) bool {
    if (response.results.len > 0) return false;
    for (response.failures) |f| {
        if (f.kind != .empty) return true;
    }
    return false;
}

fn writeBadValue(
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    id: std.json.Value,
    param: []const u8,
    value: std.json.Value,
    allowed: []const u8,
) !void {
    const shown = try std.json.Stringify.valueAlloc(arena, value, .{});
    const msg = try std.fmt.allocPrint(arena, "Unknown value in {s}: {s}. Allowed: {s}", .{ param, shown, allowed });
    try writeToolTextResult(out, id, msg, true);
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

const TestCall = struct { text: []const u8, is_error: bool };

fn testSearchCall(arena: std.mem.Allocator, cfg: ServerConfig, arguments: []const u8) !TestCall {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const msg = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"zigxng_search\",\"arguments\":{s}}}}}", .{arguments});
    var out: std.Io.Writer.Allocating = .init(arena);
    try handleMessage(std.testing.allocator, threaded.io(), cfg, msg, &out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, out.written(), .{});
    const result = parsed.value.object.get("result").?.object;
    return .{
        .text = result.get("content").?.array.items[0].object.get("text").?.string,
        .is_error = if (result.get("isError")) |v| v.bool else false,
    };
}

test "zigxng_search names an unknown engine or freshness value" {
    const t = std.testing;
    var arena_owner = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    const engine = try testSearchCall(arena, .{}, "{\"query\":\"q\",\"engines\":[\"zenn\",\"altavista\"]}");
    try t.expect(engine.is_error);
    try t.expect(std.mem.indexOf(u8, engine.text, "altavista") != null);

    const freshness = try testSearchCall(arena, .{}, "{\"query\":\"q\",\"freshness\":\"fortnight\"}");
    try t.expect(freshness.is_error);
    try t.expect(std.mem.indexOf(u8, freshness.text, "fortnight") != null);
}

test "zigxng_search sets isError when engines failed, not when they found nothing" {
    const t = std.testing;
    var arena_owner = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    // The closed local proxy port makes the engine fail without any external request.
    const cfg: ServerConfig = .{ .state_dir = state_dir, .proxy = "http://127.0.0.1:1" };
    const failed = try testSearchCall(arena, cfg, "{\"query\":\"q\",\"engines\":[\"zenn\"]}");
    try t.expect(failed.is_error);
    const body = try std.json.parseFromSlice(std.json.Value, arena, failed.text, .{});
    try t.expect(body.value == .object);
    try t.expect(std.mem.indexOf(u8, failed.text, "network") != null);

    const empty = try testSearchCall(arena, cfg, "{\"query\":\"qzxqzxqzx\",\"engines\":[\"doc_catalog\"]}");
    try t.expect(!empty.is_error);
}

test "tools/list describes every engine in types.all_engines" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try handleMessage(t.allocator, threaded.io(), .{}, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", &out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, out.written(), .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
    var buf: [32]u8 = undefined;
    const count = try std.fmt.bufPrint(&buf, "{d} ", .{types.all_engines.len});
    for (tools) |tool| try t.expect(std.mem.indexOf(u8, tool.object.get("description").?.string, count) != null);
    for (types.all_engines) |eid| {
        try t.expect(std.mem.indexOf(u8, tools[0].object.get("description").?.string, eid.name()) != null);
    }
}
