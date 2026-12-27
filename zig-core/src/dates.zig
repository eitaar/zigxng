//! Publication dates as engines write them, turned into `YYYY-MM-DD`.

const std = @import("std");

pub const Date = struct { year: u16, month: u8, day: u8 };

pub const Leading = struct { date: Date, rest: []const u8 };

pub fn format(arena: std.mem.Allocator, d: Date) ![]u8 {
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
}

/// ISO dates and bare years stay as they are. Null when the text is not a date.
pub fn normalize(arena: std.mem.Allocator, raw: []const u8, now_sec: i64) !?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len >= 10 and text[4] == '-' and text[7] == '-' and allDigits(text[0..4])) return text;
    if (text.len == 4 and allDigits(text)) return text;
    // "Sat, 26 Dec 2026 09:00:00 GMT"
    const after_weekday = if (std.mem.indexOfScalar(u8, text, ',')) |i| (if (i == 3) text[4..] else text) else text;
    var p: Parser = .{ .text = after_weekday, .now_sec = now_sec };
    return try format(arena, p.date() orelse return null);
}

/// Search pages put the date of a page in front of its snippet: "Nov 7, 2026 ... text", "2026/2/19 -text",
/// "4 days ago - text", "2日前 -text". A date without such a separator belongs to the text.
pub fn takeLeading(snippet: []const u8, now_sec: i64) ?Leading {
    var p: Parser = .{ .text = snippet, .now_sec = now_sec };
    const found = p.date() orelse return null;
    p.skipSpaces();
    const rest = p.text[p.pos..];
    for ([_][]const u8{ "...", "-", "—", "–", "·", "…" }) |separator| {
        if (std.mem.startsWith(u8, rest, separator)) return .{ .date = found, .rest = std.mem.trimStart(u8, rest[separator.len..], " ") };
    }
    return null;
}

const Parser = struct {
    text: []const u8,
    now_sec: i64,
    pos: usize = 0,

    fn date(self: *Parser) ?Date {
        self.skipSpaces();
        const start = self.pos;
        if (self.word()) |w| { // "Nov 7, 2026"
            const month = monthNumber(w) orelse return null;
            _ = self.literal(".");
            self.skipSpaces();
            const day = self.number(2) orelse return null;
            if (!self.literal(",")) return null;
            self.skipSpaces();
            return valid(self.number(4) orelse return null, month, day);
        }
        const first = self.number(4) orelse return null;
        if (self.pos - start == 4) { // "2026/2/19", "2026年2月19日", "2026-02-19", "2026.2.19"
            const japanese = self.literal("年");
            if (!japanese and !self.literal("/") and !self.literal("-") and !self.literal(".")) return null;
            const month = self.number(2) orelse return null;
            if (japanese) {
                if (!self.literal("月")) return null;
            } else if (!self.literal("/") and !self.literal("-") and !self.literal(".")) return null;
            const day = self.number(2) orelse return null;
            if (japanese and !self.literal("日")) return null;
            return valid(first, @intCast(month), day);
        }
        if (self.age(first)) |seconds| return fromSeconds(self.now_sec - seconds);
        self.skipSpaces(); // "26 Dec 2026"
        const month = monthNumber(self.word() orelse return null) orelse return null;
        self.skipSpaces();
        return valid(self.number(4) orelse return null, month, first);
    }

    /// The rest of "4 days ago" or "2日前", in seconds.
    fn age(self: *Parser, count: u32) ?i64 {
        const start = self.pos;
        const units = [_]struct { ja: []const u8, en: []const u8, seconds: i64 }{
            .{ .ja = "秒前", .en = "second", .seconds = 1 },
            .{ .ja = "分前", .en = "minute", .seconds = std.time.s_per_min },
            .{ .ja = "時間前", .en = "hour", .seconds = std.time.s_per_hour },
            .{ .ja = "日前", .en = "day", .seconds = std.time.s_per_day },
            .{ .ja = "週間前", .en = "week", .seconds = std.time.s_per_week },
            .{ .ja = "か月前", .en = "month", .seconds = 30 * std.time.s_per_day },
            .{ .ja = "年前", .en = "year", .seconds = 365 * std.time.s_per_day },
        };
        self.skipSpaces();
        for (units) |unit| {
            if (self.literal(unit.ja)) return unit.seconds * count;
        }
        if (self.word()) |w| {
            const singular = std.mem.trimEnd(u8, w, "s");
            self.skipSpaces();
            for (units) |unit| {
                if (std.ascii.eqlIgnoreCase(singular, unit.en) and self.literal("ago")) return unit.seconds * count;
            }
        }
        self.pos = start;
        return null;
    }

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.text.len and self.text[self.pos] == ' ') self.pos += 1;
    }

    fn literal(self: *Parser, expected: []const u8) bool {
        if (!std.mem.startsWith(u8, self.text[self.pos..], expected)) return false;
        self.pos += expected.len;
        return true;
    }

    fn word(self: *Parser) ?[]const u8 {
        const start = self.pos;
        while (self.pos < self.text.len and std.ascii.isAlphabetic(self.text[self.pos])) self.pos += 1;
        return if (self.pos > start) self.text[start..self.pos] else null;
    }

    fn number(self: *Parser, max_digits: usize) ?u32 {
        const start = self.pos;
        while (self.pos < self.text.len and self.pos - start < max_digits and std.ascii.isDigit(self.text[self.pos])) self.pos += 1;
        return std.fmt.parseInt(u32, self.text[start..self.pos], 10) catch null;
    }
};

fn allDigits(text: []const u8) bool {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn valid(year: u32, month: u32, day: u32) ?Date {
    if (year < 1970 or year > 2100 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}

fn monthNumber(name: []const u8) ?u8 {
    const names = [_][]const u8{ "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december" };
    if (name.len < 3) return null;
    for (names, 1..) |full, number| {
        const shortened = if (name.len == 4 and number == 9) full[0..4] else if (name.len == 3) full[0..3] else full;
        if (std.ascii.eqlIgnoreCase(name, shortened)) return @intCast(number);
    }
    return null;
}

pub fn fromSeconds(sec: i64) Date {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(sec, 0)) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return .{ .year = year_day.year, .month = month_day.month.numeric(), .day = month_day.day_index + 1 };
}

const test_now: i64 = 1_798_329_600; // 2026-12-27

test "dates in front of a snippet are taken out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][3][]const u8{
        .{ "Nov 7, 2026 ... None of this is a bug.", "2026-11-07", "None of this is a bug." },
        .{ "January 6, 2026 - When CREATE INDEX", "2026-01-06", "When CREATE INDEX" },
        .{ "Sept 3, 2024 - x", "2024-09-03", "x" },
        .{ "2026/2/11 -ポイント", "2026-02-11", "ポイント" },
        .{ "4 days ago - Then, on timeout", "2026-12-23", "Then, on timeout" },
        .{ "1 month ago - x", "2026-11-27", "x" },
        .{ "2日前 -Because", "2026-12-25", "Because" },
        .{ "20時間前 -本文", "2026-12-26", "本文" },
        .{ "2026年2月19日 — 本文", "2026-02-19", "本文" },
    };
    for (cases) |case| {
        const got = takeLeading(case[0], test_now) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case[1], try format(arena.allocator(), got.date));
        try std.testing.expectEqualStrings(case[2], got.rest);
    }
}

test "text that only starts like a date is left alone" {
    const texts = [_][]const u8{ "2017年6月7日閲覧。", "15日 - 住宅ローン", "2026/13/40 - x", "May the force", "3 days of rain - x", "In 2017 we launched", "", "2026" };
    for (texts) |text| try std.testing.expect(takeLeading(text, test_now) == null);
}

test "publication dates of all engines become ISO dates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("2026-12-26", (try normalize(a, "Sat, 26 Dec 2026 09:00:00 GMT", test_now)).?);
    try eq("2026-12-20T00:00:00Z", (try normalize(a, " 2026-12-20T00:00:00Z\n", test_now)).?);
    try eq("2017", (try normalize(a, "2017", test_now)).?);
    try std.testing.expect(try normalize(a, "soon", test_now) == null);
}
