//! Text helpers without dependencies.

const std = @import("std");

/// Cuts at most `max_bytes`, never inside a character.
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

test "truncation never splits a character" {
    try std.testing.expectEqualStrings("日", truncateUtf8("日本", 5));
    try std.testing.expectEqualStrings("日本", truncateUtf8("日本", 6));
    try std.testing.expectEqualStrings("", truncateUtf8("日本", 2));
}
