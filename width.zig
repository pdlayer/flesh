//! Display width of characters. Our own table instead of libc's wcwidth so
//! answers do not differ between C libraries or locales.

const std = @import("std");

const Range = struct { u21, u21 };

// Zero-width: combining marks, joiners, variation selectors.
const zero_table = [_]Range{
    .{ 0x0300, 0x036F },
    .{ 0x0483, 0x0489 },
    .{ 0x0591, 0x05BD },
    .{ 0x0610, 0x061A },
    .{ 0x064B, 0x065F },
    .{ 0x0670, 0x0670 },
    .{ 0x06D6, 0x06DC },
    .{ 0x06DF, 0x06E4 },
    .{ 0x0900, 0x0903 },
    .{ 0x093A, 0x094F },
    .{ 0x0E31, 0x0E31 },
    .{ 0x0E34, 0x0E3A },
    .{ 0x0E47, 0x0E4E },
    .{ 0x1AB0, 0x1AFF },
    .{ 0x1DC0, 0x1DFF },
    .{ 0x200B, 0x200F },
    .{ 0x202A, 0x202E },
    .{ 0x2060, 0x2064 },
    .{ 0x20D0, 0x20FF },
    .{ 0xFE00, 0xFE0F },
    .{ 0xFE20, 0xFE2F },
    .{ 0xFEFF, 0xFEFF },
    .{ 0xE0100, 0xE01EF },
};

// Double-width: East Asian wide/fullwidth and emoji presentation.
const wide_table = [_]Range{
    .{ 0x1100, 0x115F },
    .{ 0x231A, 0x231B },
    .{ 0x2329, 0x232A },
    .{ 0x23E9, 0x23EC },
    .{ 0x23F0, 0x23F0 },
    .{ 0x23F3, 0x23F3 },
    .{ 0x25FD, 0x25FE },
    .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 },
    .{ 0x267F, 0x267F },
    .{ 0x2693, 0x2693 },
    .{ 0x26A1, 0x26A1 },
    .{ 0x26AA, 0x26AB },
    .{ 0x26BD, 0x26BE },
    .{ 0x26C4, 0x26C5 },
    .{ 0x26CE, 0x26CE },
    .{ 0x26D4, 0x26D4 },
    .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },
    .{ 0x26F5, 0x26F5 },
    .{ 0x26FA, 0x26FA },
    .{ 0x26FD, 0x26FD },
    .{ 0x2705, 0x2705 },
    .{ 0x270A, 0x270B },
    .{ 0x2728, 0x2728 },
    .{ 0x274C, 0x274C },
    .{ 0x274E, 0x274E },
    .{ 0x2753, 0x2755 },
    .{ 0x2757, 0x2757 },
    .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },
    .{ 0x27BF, 0x27BF },
    .{ 0x2B1B, 0x2B1C },
    .{ 0x2B50, 0x2B50 },
    .{ 0x2B55, 0x2B55 },
    .{ 0x2E80, 0x303E },
    .{ 0x3041, 0x33FF },
    .{ 0x3400, 0x4DBF },
    .{ 0x4E00, 0x9FFF },
    .{ 0xA000, 0xA4CF },
    .{ 0xA960, 0xA97F },
    .{ 0xAC00, 0xD7A3 },
    .{ 0xF900, 0xFAFF },
    .{ 0xFE10, 0xFE19 },
    .{ 0xFE30, 0xFE6F },
    .{ 0xFF00, 0xFF60 },
    .{ 0xFFE0, 0xFFE6 },
    .{ 0x16FE0, 0x16FE4 },
    .{ 0x17000, 0x18AFF },
    .{ 0x1B000, 0x1B2FF },
    .{ 0x1F004, 0x1F004 },
    .{ 0x1F0CF, 0x1F0CF },
    .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A },
    .{ 0x1F200, 0x1F251 },
    .{ 0x1F300, 0x1F64F },
    .{ 0x1F680, 0x1F6FF },
    .{ 0x1F7E0, 0x1F7EB },
    .{ 0x1F90C, 0x1F9FF },
    .{ 0x1FA70, 0x1FAFF },
    .{ 0x20000, 0x2FFFD },
    .{ 0x30000, 0x3FFFD },
};

fn inTable(cp: u21, table: []const Range) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < table[mid][0]) {
            hi = mid;
        } else if (cp > table[mid][1]) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Columns a character takes on screen. Control characters are drawn by
/// the editor as `^X`, so they count as two.
pub fn charWidth(cp: u21) usize {
    if (cp < 0x20 or cp == 0x7f) return 2;
    if (cp < 0x300) return 1;
    if (inTable(cp, &zero_table)) return 0;
    if (inTable(cp, &wide_table)) return 2;
    return 1;
}

/// Width of text that may contain ANSI escape sequences (as prompts do);
/// the sequences take no space.
pub fn strWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i += 1;
            if (i < s.len) {
                if (s[i] == '[') {
                    i += 1;
                    while (i < s.len) {
                        const c = s[i];
                        i += 1;
                        if (c >= '@' and c <= '~') break;
                    }
                } else if (s[i] == ']') {
                    i += 1;
                    // OSC, ended by BEL or ESC \.
                    while (i < s.len) {
                        const c = s[i];
                        i += 1;
                        if (c == 0x07) break;
                        if (c == 0x1b) {
                            if (i < s.len) i += 1;
                            break;
                        }
                    }
                }
            }
            continue;
        }
        if (s[i] == '\n') {
            w = 0;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            w += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            w += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            w += 1;
            i += 1;
            continue;
        };
        w += charWidth(cp);
        i += seq_len;
    }
    return w;
}

test "widths" {
    try std.testing.expectEqual(@as(usize, 1), charWidth('a'));
    try std.testing.expectEqual(@as(usize, 1), charWidth('ж'));
    try std.testing.expectEqual(@as(usize, 2), charWidth('中'));
    try std.testing.expectEqual(@as(usize, 0), charWidth(0x0301));
    try std.testing.expectEqual(@as(usize, 5), strWidth("\x1b[1;32mок\x1b[0m $ "));
    try std.testing.expectEqual(@as(usize, 2), strWidth("line1\nab"));
}
