//! Text helpers without dependencies.

const std = @import("std");

/// Cuts at most `max_bytes`, never inside a character.
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

/// Bytes that are not UTF-8 become U+FFFD. JSON has no way to write them as a string.
pub fn toUtf8(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return arena.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const char = if (len > 0 and i + len <= s.len) s[i .. i + len] else "";
        if (char.len > 0 and std.unicode.utf8ValidateSlice(char)) {
            try out.appendSlice(arena, char);
            i += char.len;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

test "text that is not UTF-8 is repaired" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("日\u{FFFD}a", try toUtf8(arena.allocator(), "日\xE3a"));
    try std.testing.expectEqualStrings("ok", try toUtf8(arena.allocator(), "ok"));
}

test "truncation never splits a character" {
    try std.testing.expectEqualStrings("日", truncateUtf8("日本", 5));
    try std.testing.expectEqualStrings("日本", truncateUtf8("日本", 6));
    try std.testing.expectEqualStrings("", truncateUtf8("日本", 2));
}
