//! GitHub Search Repositories REST API adapter.

const std = @import("std");
const types = @import("../types.zig");
const http = @import("../http_client.zig");
const common = @import("engines.zig");

const RepoItem = struct {
    full_name: []const u8 = "",
    html_url: []const u8 = "",
    description: ?[]const u8 = null,
    stargazers_count: u64 = 0,
    updated_at: ?[]const u8 = null,
};

const GhResponse = struct {
    total_count: u64 = 0,
    items: []const RepoItem = &.{},
};

pub fn search(arena: std.mem.Allocator, req: types.SearchRequest) !types.EngineOutcome {
    const encoded = try common.urlEncode(arena, req.query);
    const per_page = @min(@max(req.max_results, 5), 20);
    const url = try std.fmt.allocPrint(
        arena,
        "https://api.github.com/search/repositories?q={s}&per_page={d}",
        .{ encoded, per_page },
    );

    var hdrs: std.ArrayList([]const u8) = .empty;
    try hdrs.append(arena, "Accept: application/vnd.github+json");
    if (req.github_token) |tok| {
        const auth = try std.fmt.allocPrint(arena, "Authorization: Bearer {s}", .{tok});
        try hdrs.append(arena, auth);
    }

    const resp = http.get(arena, url, .{
        .timeout_ms = req.timeout_ms,
        .deadline = req.deadline,
        .proxy = req.proxy,
        .impersonate = false,
        .user_agent = http.api_user_agent,
        .headers = hdrs.items,
    }) catch |err| return common.mapHttpError(.github, err);

    if (resp.status == 403 or resp.status == 429) {
        return .{ .err = .{ .engine = .github, .kind = .rate_limited, .detail = "GitHub API rate limit", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }
    if (resp.status != 200) {
        return .{ .err = .{ .engine = .github, .kind = .network, .detail = "non-200 HTTP status", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    const parsed = std.json.parseFromSlice(GhResponse, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return .{ .err = .{ .engine = .github, .kind = .parser_broken, .detail = "invalid JSON from GitHub API", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    };

    if (parsed.value.items.len == 0) {
        return .{ .err = .{ .engine = .github, .kind = .empty, .detail = "0 results", .http_status = resp.status, .elapsed_ms = resp.elapsed_ms } };
    }

    var out: std.ArrayList(types.RawResult) = .empty;
    for (parsed.value.items, 0..) |item, idx| {
        const desc = item.description orelse "";
        const content = if (desc.len > 0)
            try std.fmt.allocPrint(arena, "{s} (★{d})", .{ desc, item.stargazers_count })
        else
            try std.fmt.allocPrint(arena, "GitHub repository (★{d})", .{item.stargazers_count});

        try out.append(arena, .{
            .url = item.html_url,
            .title = item.full_name,
            .content = content,
            .engine = .github,
            .position = idx + 1,
            .published_date = item.updated_at,
        });
    }

    return .{ .ok = .{
        .results = try out.toOwnedSlice(arena),
        .elapsed_ms = resp.elapsed_ms,
    } };
}
