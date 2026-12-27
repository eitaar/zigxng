//! `zigxng` CLI entry point.

const std = @import("std");
const cli = @import("cli.zig");
const types = @import("types.zig");
const router = @import("router.zig");
const runner = @import("runner.zig");
const output = @import("output.zig");
const guard = @import("guard.zig");
const js_runner = @import("js_runner.zig");
const mcp = @import("mcp.zig");
const server = @import("server.zig");
const engines = @import("engines/engines.zig");
const sys = @import("shared/sys.zig");

fn resolveDefaultStateDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("ZIGXNG_STATE_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    if (env.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) return std.fmt.allocPrint(arena, "{s}/zigxng", .{xdg}) catch null;
    }
    if (sys.os == .windows) {
        const local = env.get("LOCALAPPDATA") orelse return null;
        return std.fs.path.join(arena, &.{ local, "zigxng" }) catch null;
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return std.fmt.allocPrint(arena, "{s}/.cache/zigxng", .{home}) catch null;
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;
    sys.useUtf8Console();

    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    var stderr_buf: [2048]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buf);

    const gh_token = init.environ_map.get("GITHUB_TOKEN");
    const marg_key = init.environ_map.get("MARGINALIA_API_KEY");
    const default_proxy = init.environ_map.get("ZIGXNG_PROXY");
    const default_state_dir = resolveDefaultStateDir(arena, init.environ_map);

    const cmd = cli.parse(arena, args[@min(1, args.len)..], gh_token, marg_key, default_proxy, default_state_dir) catch |err| {
        try stderr.interface.print("zigxng: {s}\n\n{s}", .{ @errorName(err), cli.usage });
        try stderr.interface.flush();
        return 2;
    };

    switch (cmd) {
        .help => {
            try stdout.interface.writeAll(cli.usage);
            try stdout.interface.flush();
            return 0;
        },
        .version => {
            try stdout.interface.writeAll("zigxng " ++ types.version ++ "\n");
            try stdout.interface.flush();
            return 0;
        },
        .search => |req| {
            var res = try runner.executeSearch(init.gpa, io, req);
            defer res.deinit();

            try output.writeResponse(&stdout.interface, res.response, req.format, req.explain);
            try stdout.interface.flush();

            if (req.format != .json) {
                for (res.response.failures) |f| {
                    try stderr.interface.print("warn: engine={s} kind={s} detail={s}\n", .{ f.engine.name(), f.kind.label(), f.detail });
                }
                try stderr.interface.flush();
            }
            return if (res.response.results.len > 0) 0 else 1;
        },
        .check_engines => |cfg| {
            return try runCheckEngines(init.gpa, io, arena, &stdout.interface, cfg.json, cfg.timeout_ms, cfg.proxy, cfg.github_token, cfg.marginalia_api_key, cfg.state_dir);
        },
        .mcp => |cfg| {
            return try mcp.serve(init.gpa, io, .{
                .timeout_ms = cfg.timeout_ms,
                .proxy = cfg.proxy,
                .github_token = cfg.github_token,
                .marginalia_api_key = cfg.marginalia_api_key,
                .state_dir = cfg.state_dir,
            });
        },
        .serve => |cfg| {
            return try server.serve(init.gpa, io, .{
                .bind = cfg.bind,
                .port = cfg.port,
                .timeout_ms = cfg.timeout_ms,
                .proxy = cfg.proxy,
                .github_token = cfg.github_token,
                .marginalia_api_key = cfg.marginalia_api_key,
                .state_dir = cfg.state_dir,
            }, &stderr.interface);
        },
    }
}

fn runCheckEngines(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    as_json: bool,
    timeout_ms: u31,
    proxy: ?[]const u8,
    github_token: ?[]const u8,
    marginalia_api_key: ?[]const u8,
    state_dir: ?[]const u8,
) !u8 {
    var guard_db_opt = guard.openDefault(gpa, io, state_dir);
    defer if (guard_db_opt) |*db| db.close();

    var js: std.json.Stringify = .{ .writer = out };
    if (as_json) try js.beginArray();

    var any_ok = false;
    for (types.all_engines) |eid| {
        const ts0 = std.Io.Clock.real.now(io);
        const now_sec: i64 = @intCast(@divTrunc(ts0.nanoseconds, std.time.ns_per_s));
        const now_ms: i64 = @intCast(@divTrunc(ts0.nanoseconds, std.time.ns_per_ms));

        var skipped_detail: ?[]const u8 = null;
        if (guard_db_opt) |*db| {
            switch (db.reserve(eid, now_sec, now_ms, 10_000)) {
                .proceed => {},
                .wait_ms => |w| {
                    std.Io.sleep(io, .fromMilliseconds(@intCast(w)), .awake) catch {};
                },
                .skip_spacing => |w| {
                    skipped_detail = try std.fmt.allocPrint(arena, "polite spacing skip ({d}ms wait)", .{w});
                },
                .skip_cooldown => |cd| {
                    skipped_detail = try std.fmt.allocPrint(arena, "cooldown ({d}s remaining, blocks={d})", .{ cd.remaining_sec, cd.consecutive_blocks });
                },
            }
        }

        const outcome: types.EngineOutcome = if (skipped_detail) |det|
            .{ .err = .{ .engine = eid, .kind = .cooldown, .detail = det } }
        else blk: {
            const probe_q = switch (eid) {
                .yahoo_jp => "国税庁 医療費控除",
                .egov_laws => "著作権法",
                .zenn, .qiita => "Rust 所有権",
                .arxiv, .openalex, .europepmc, .dblp => "attention is all you need",
                else => "zig programming language",
            };
            const is_ja = router.containsJapanese(probe_q);
            const res = try engines.runEngine(arena, eid, .{
                .query = probe_q,
                .max_results = 15,
                .timeout_ms = timeout_ms,
                .proxy = proxy,
                .github_token = github_token,
                .marginalia_api_key = marginalia_api_key,
                .state_dir = state_dir,
            }, is_ja);
            if (guard_db_opt) |*db| {
                const ts1 = std.Io.Clock.real.now(io);
                const now1_sec: i64 = @intCast(@divTrunc(ts1.nanoseconds, std.time.ns_per_s));
                const now1_ms: i64 = @intCast(@divTrunc(ts1.nanoseconds, std.time.ns_per_ms));
                const retry_after: i64 = switch (res) {
                    .err => |f| f.retry_after_sec,
                    .ok => 0,
                };
                db.recordOutcome(eid, res, now1_sec, now1_ms, retry_after);
                db.keepSession(gpa, eid, res, now1_sec);
            }
            break :blk res;
        };

        switch (outcome) {
            .ok => |ok| {
                any_ok = true;
                if (as_json) {
                    try js.beginObject();
                    try js.objectField("engine");
                    try js.write(eid.name());
                    try js.objectField("status");
                    try js.write("ok");
                    try js.objectField("count");
                    try js.write(ok.results.len);
                    try js.objectField("elapsed_ms");
                    try js.write(ok.elapsed_ms);
                    try js.endObject();
                } else {
                    try out.print("OK    {s: <10} count={d: <3} elapsed={d}ms\n", .{ eid.name(), ok.results.len, ok.elapsed_ms });
                }
            },
            .err => |f| {
                if (as_json) {
                    try js.beginObject();
                    try js.objectField("engine");
                    try js.write(eid.name());
                    try js.objectField("status");
                    try js.write(f.kind.label());
                    try js.objectField("http_status");
                    try js.write(f.http_status);
                    try js.objectField("detail");
                    try js.write(f.detail);
                    try js.objectField("elapsed_ms");
                    try js.write(f.elapsed_ms);
                    try js.endObject();
                } else {
                    const tag = if (f.kind == .cooldown) "COOL" else "FAIL";
                    try out.print("{s: <5} {s: <10} kind={s: <14} http={d} detail={s}\n", .{ tag, eid.name(), f.kind.label(), f.http_status, f.detail });
                }
            },
        }
    }

    if (as_json) {
        try js.endArray();
        try out.writeByte('\n');
    }
    try out.flush();
    return if (any_ok) 0 else 1;
}

test {
    _ = engines;
    _ = guard;
    _ = js_runner;
    _ = mcp;
    _ = server;
    _ = sys;
}
