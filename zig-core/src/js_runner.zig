//! Layer 3 in-process JavaScript + DOM evaluator (Zero-Chrome).
//! Wraps Zrawl's `js_dom.zig` (QuickJS-NG + lexbor DOM) with strict bounds:
//! - 64 MiB JS heap cap
//! - 500 ms wall-clock script timeout
//! - Zero external subrequests by default (protects user IP from tracker/beacon leaks)
//!
//! Returns the post-script HTML and any `document.cookie` writes for `guard.zig`.

const std = @import("std");
const js_dom = @import("shared/js_dom.zig");

pub const Layer3Result = struct {
    html: []u8,
    cookies: [][]u8,
    nodes_added: usize,

    pub fn deinit(self: *Layer3Result, allocator: std.mem.Allocator) void {
        allocator.free(self.html);
        for (self.cookies) |ck| {
            std.crypto.secureZero(u8, ck);
            allocator.free(ck);
        }
        allocator.free(self.cookies);
        self.* = undefined;
    }
};

/// Evaluates inline scripts in `html` inside an isolated QuickJS-NG + lexbor sandbox.
/// Returns null if evaluation fails or produces neither DOM mutations nor cookie writes.
pub fn evaluateInProcess(
    allocator: std.mem.Allocator,
    html: []const u8,
    base_url: []const u8,
) ?Layer3Result {
    var res = js_dom.run(allocator, html, base_url, .{
        .fetch_fn = null,
        .memory_limit = 64 << 20,
        .stack_limit = 1 << 20,
        .timeout_ms = 500,
        .max_subrequests = 0,
        .cross_origin_scripts = false,
    }) catch return null;

    if (res.nodes_added == 0 and res.cookies.len == 0) {
        res.deinit(allocator);
        return null;
    }

    const out_html = res.html;
    const out_cookies = res.cookies;
    const added = res.nodes_added;

    // Free fields we don't keep while transferring ownership of `html` and `cookies`.
    if (res.navigation) |s| allocator.free(s);
    if (res.first_error) |s| allocator.free(s);

    return .{
        .html = out_html,
        .cookies = out_cookies,
        .nodes_added = added,
    };
}

test "layer 3 evaluates inline DOM mutation and document.cookie without Chrome" {
    const t = std.testing;
    const html =
        \\<html><body>
        \\<div id="root"></div>
        \\<script>
        \\  document.cookie = "session_ok=1; Path=/";
        \\  var a = document.createElement("a");
        \\  a.setAttribute("href", "https://ziglang.org/");
        \\  a.textContent = "Zig Home";
        \\  document.getElementById("root").appendChild(a);
        \\</script>
        \\</body></html>
    ;

    var res = evaluateInProcess(t.allocator, html, "https://example.com/search") orelse return error.TestUnexpectedResult;
    defer res.deinit(t.allocator);

    try t.expect(res.nodes_added > 0);
    try t.expect(std.mem.indexOf(u8, res.html, "https://ziglang.org/") != null);
    try t.expectEqual(@as(usize, 1), res.cookies.len);
    try t.expect(std.mem.startsWith(u8, res.cookies[0], "session_ok=1"));
}
