//! Terminal key sequence decoder (VT100/xterm/CSI/SS3/Alt/bracketed paste).

const std = @import("std");
const posix = std.posix;

pub const Key = union(enum) {
    char: u21,
    /// Ctrl plus a letter, given in lower case: Ctrl+A is .{ .ctrl = 'a' }.
    ctrl: u8,
    alt: u21,
    enter,
    alt_enter,
    tab,
    back_tab,
    backspace,
    ctrl_backspace,
    alt_backspace,
    delete,
    left,
    right,
    up,
    down,
    ctrl_left,
    ctrl_right,
    home,
    end,
    page_up,
    page_down,
    insert,
    esc,
    /// Text pasted with bracketed paste: owned by caller (allocated via KeyReader's allocator).
    paste: []u8,
    /// A sequence this terminal sent that flesh does not know.
    unknown,

    pub fn deinit(self: Key, allocator: std.mem.Allocator) void {
        switch (self) {
            .paste => |s| allocator.free(s),
            else => {},
        }
    }
};

pub const ReadKeyError = error{
    Interrupted,
    EndOfStream,
    ReadFailed,
    OutOfMemory,
};

/// How long to wait after ESC for the rest of a sequence.
const esc_timeout_ms: i32 = 50;

pub const KeyReader = struct {
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    buf: std.ArrayList(u8) = .empty,
    pos: usize = 0,

    pub fn init(allocator: std.mem.Allocator, fd: posix.fd_t) KeyReader {
        return .{ .allocator = allocator, .fd = fd };
    }

    pub fn deinit(self: *KeyReader) void {
        self.buf.deinit(self.allocator);
    }

    fn hasBuffered(self: *const KeyReader) bool {
        return self.pos < self.buf.items.len;
    }

    fn fill(self: *KeyReader, timeout_ms: i32) ReadKeyError!bool {
        if (timeout_ms >= 0) {
            var pfd = [_]posix.pollfd{.{
                .fd = self.fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const r = std.c.poll(&pfd, 1, timeout_ms);
            if (r < 0) {
                if (posix.errno(r) == .INTR) return error.Interrupted;
                return error.ReadFailed;
            }
            if (r == 0) return false;
        }
        var tmp: [256]u8 = undefined;
        const n = std.c.read(self.fd, &tmp, tmp.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) return error.Interrupted;
            return error.ReadFailed;
        }
        if (n == 0) return error.EndOfStream;
        if (self.pos >= self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.pos = 0;
        }
        try self.buf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
        return true;
    }

    fn nextByte(self: *KeyReader, timeout_ms: i32) ReadKeyError!?u8 {
        if (!self.hasBuffered()) {
            if (!try self.fill(timeout_ms)) return null;
        }
        const b = self.buf.items[self.pos];
        self.pos += 1;
        if (self.pos >= self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.pos = 0;
        }
        return b;
    }

    /// Waits until a key or `other` is readable, without consuming anything.
    /// True means `other` is ready and no key is pending.
    pub fn waitOther(self: *KeyReader, other: posix.fd_t) ReadKeyError!bool {
        if (self.hasBuffered() or other < 0) return false;
        var fds = [_]posix.pollfd{
            .{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = other, .events = posix.POLL.IN, .revents = 0 },
        };
        const r = std.c.poll(&fds, 2, -1);
        if (r < 0) {
            if (posix.errno(r) == .INTR) return error.Interrupted;
            return error.ReadFailed;
        }
        return fds[0].revents == 0 and fds[1].revents != 0;
    }

    /// Blocks until a key arrives. `error.Interrupted` means a signal arrived first.
    pub fn readKey(self: *KeyReader) ReadKeyError!Key {
        const b = (try self.nextByte(-1)) orelse 0;
        return switch (b) {
            0x1b => try self.escape(),
            '\r', '\n' => .enter,
            '\t' => .tab,
            0x7f => .backspace,
            0x08 => .ctrl_backspace,
            0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => .{ .ctrl = 'a' + b - 1 },
            0x1c...0x1f => .{ .ctrl = '\\' + b - 0x1c },
            0x00 => .{ .ctrl = ' ' },
            else => .{ .char = try self.readUtf8(b) },
        };
    }

    fn readUtf8(self: *KeyReader, first: u8) ReadKeyError!u21 {
        const len: usize = switch (first) {
            0x00...0x7f => return first,
            0xc0...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf7 => 4,
            else => return 0xFFFD,
        };
        var bytes: [4]u8 = undefined;
        bytes[0] = first;
        var count: usize = 1;
        while (count < len) : (count += 1) {
            bytes[count] = (try self.nextByte(esc_timeout_ms)) orelse break;
        }
        return std.unicode.utf8Decode(bytes[0..count]) catch 0xFFFD;
    }

    fn escape(self: *KeyReader) ReadKeyError!Key {
        const b = (try self.nextByte(esc_timeout_ms)) orelse return .esc;
        return switch (b) {
            '[' => try self.csi(),
            'O' => switch ((try self.nextByte(esc_timeout_ms)) orelse 0) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => .unknown,
            },
            '\r', '\n' => .alt_enter,
            0x7f, 0x08 => .alt_backspace,
            0x1b => .esc,
            else => .{ .alt = try self.readUtf8(b) },
        };
    }

    fn csi(self: *KeyReader) ReadKeyError!Key {
        var params_buf: [64]u8 = undefined;
        var params_len: usize = 0;
        const fin: u8 = while (true) {
            const b = (try self.nextByte(esc_timeout_ms)) orelse return .unknown;
            if (b >= 0x40 and b <= 0x7e) break b;
            if (params_len < params_buf.len) {
                params_buf[params_len] = b;
                params_len += 1;
            }
        };
        const params = params_buf[0..params_len];
        var parts = std.mem.splitScalar(u8, params, ';');
        const first = parts.next() orelse "";
        const second = parts.next();
        const mods: u32 = if (second) |m| (std.fmt.parseInt(u32, m, 10) catch 1) else 1;
        // xterm modifier codes: 3 = Alt, 5 = Ctrl.
        const ctrl_or_alt = mods == 5 or mods == 3;

        return switch (fin) {
            'A' => .up,
            'B' => .down,
            'C' => if (ctrl_or_alt) .ctrl_right else .right,
            'D' => if (ctrl_or_alt) .ctrl_left else .left,
            'H' => .home,
            'F' => .end,
            'Z' => .back_tab,
            'u' => blk: {
                if (mods == 5 and (std.mem.eql(u8, first, "127") or std.mem.eql(u8, first, "8"))) break :blk .ctrl_backspace;
                break :blk .unknown;
            },
            '~' => blk: {
                if (std.mem.eql(u8, first, "27")) {
                    var it = std.mem.splitScalar(u8, params, ';');
                    _ = it.next();
                    const m = it.next() orelse "";
                    const code = it.next() orelse "";
                    const mval = std.fmt.parseInt(u32, m, 10) catch 1;
                    if (mval == 5 and (std.mem.eql(u8, code, "127") or std.mem.eql(u8, code, "8"))) break :blk .ctrl_backspace;
                    break :blk .unknown;
                }
                if (std.mem.eql(u8, first, "1") or std.mem.eql(u8, first, "7")) break :blk .home;
                if (std.mem.eql(u8, first, "4") or std.mem.eql(u8, first, "8")) break :blk .end;
                if (std.mem.eql(u8, first, "2")) break :blk .insert;
                if (std.mem.eql(u8, first, "3")) break :blk .delete;
                if (std.mem.eql(u8, first, "5")) break :blk .page_up;
                if (std.mem.eql(u8, first, "6")) break :blk .page_down;
                if (std.mem.eql(u8, first, "200")) break :blk .{ .paste = try self.readPaste() };
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    fn readPaste(self: *KeyReader) ReadKeyError![]u8 {
        const end_seq = "\x1b[201~";
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(self.allocator);
        while (true) {
            const b = (try self.nextByte(1000)) orelse break;
            try raw.append(self.allocator, b);
            if (std.mem.endsWith(u8, raw.items, end_seq)) {
                raw.shrinkRetainingCapacity(raw.items.len - end_seq.len);
                break;
            }
        }
        // Terminals send newlines in pastes as carriage returns.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var i: usize = 0;
        while (i < raw.items.len) {
            if (raw.items[i] == '\r') {
                try out.append(self.allocator, '\n');
                if (i + 1 < raw.items.len and raw.items[i + 1] == '\n') {
                    i += 2;
                } else {
                    i += 1;
                }
            } else {
                try out.append(self.allocator, raw.items[i]);
                i += 1;
            }
        }
        return try out.toOwnedSlice(self.allocator);
    }
};
