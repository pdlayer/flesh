//! CRC-32 (IEEE), to notice records damaged by a crash or a full disk.

const std = @import("std");

pub fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

test "known value" {
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), crc32("123456789"));
}
