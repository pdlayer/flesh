//! Terminal handling: raw mode, key decoding, window size, and character widths.
//! Kept free of curses/terminfo so the shell works identically on glibc and musl.

const std = @import("std");
const posix = std.posix;
const sys = @import("sys.zig");

pub const keys = @import("keys.zig");
pub const width = @import("width.zig");

pub const Key = keys.Key;
pub const KeyReader = keys.KeyReader;
pub const charWidth = width.charWidth;
pub const strWidth = width.strWidth;

/// Puts the terminal in raw mode and restores the previous mode on `deinit`.
pub const RawMode = struct {
    fd: posix.fd_t,
    saved: posix.termios,

    pub fn enable(fd: posix.fd_t) !RawMode {
        const saved = sys.tcGetAttr(fd) orelse return error.TcGetAttrFailed;
        var raw = saved;
        // Keystrokes arrive one by one and unechoed; Ctrl+C and Ctrl+Z come in as bytes.
        // Output processing stays on so "\n" still means a new line.
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.ISTRIP = false;
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        sys.tcSetAttr(fd, raw);
        return .{ .fd = fd, .saved = saved };
    }

    pub fn deinit(self: *const RawMode) void {
        sys.tcSetAttr(self.fd, self.saved);
    }
};

/// Terminal width in columns; 80 when it cannot be determined.
pub fn columns(fd: posix.fd_t) usize {
    var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (std.c.ioctl(fd, posix.T.IOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.col > 0) {
        return ws.col;
    }
    return 80;
}

pub fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const rc = std.c.write(fd, rest.ptr, rest.len);
        if (rc < 0) {
            const err = posix.errno(rc);
            if (err == .INTR) continue;
            return error.WriteFailed;
        }
        rest = rest[@intCast(rc)..];
    }
}
