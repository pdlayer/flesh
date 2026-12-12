//! I/O builtins: `echo`, `printf`, `read`, `mapfile`/`readarray`.

const std = @import("std");
const posix = std.posix;
const arith = @import("../arith.zig");
const traps = @import("../traps.zig");
const sys = @import("../sys.zig");
const shell_mod = @import("../shell.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

/// `struct tm` is identical on every 64-bit Linux libc we target.
const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timep: *const c_long, result: *Tm) ?*Tm;
extern "c" fn strftime(s: [*]u8, max: usize, format: [*:0]const u8, tm: *const Tm) usize;
extern "c" fn tzset() void;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Interprets backslash escapes. Returns false when `\c` requests stopping output.
fn unescapeInto(allocator: std.mem.Allocator, s: []const u8, out: *std.ArrayList(u8), octal_needs_zero: bool) !bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            try out.append(allocator, s[i]);
            i += 1;
            continue;
        }
        i += 1;
        const c = s[i];
        switch (c) {
            'a' => try out.append(allocator, 0x07),
            'b' => try out.append(allocator, 0x08),
            'c' => return false,
            'e' => try out.append(allocator, 0x1b),
            'f' => try out.append(allocator, 0x0c),
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'v' => try out.append(allocator, 0x0b),
            '\\' => try out.append(allocator, '\\'),
            '0'...'7' => {
                if (!octal_needs_zero or c == '0') {
                    const start = if (octal_needs_zero) i + 1 else i;
                    var v: u32 = 0;
                    var j = start;
                    while (j < s.len and j < start + 3 and s[j] >= '0' and s[j] <= '7') : (j += 1) {
                        v = v * 8 + (s[j] - '0');
                    }
                    try out.append(allocator, @truncate(v));
                    i = j;
                    continue;
                }
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            else => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
        }
        i += 1;
    }
    return true;
}

fn isEchoOption(s: []const u8) bool {
    if (s.len < 2 or s[0] != '-') return false;
    for (s[1..]) |c| {
        if (c != 'n' and c != 'e' and c != 'E') return false;
    }
    return true;
}

pub fn echo(sh: *Shell, args: []const []const u8) i32 {
    var rest = args[1..];
    const bash_style = sh.opts.get("bash") == true;
    var newline = true;
    var escapes = !bash_style;
    if (bash_style) {
        while (rest.len > 0 and isEchoOption(rest[0])) {
            for (rest[0][1..]) |c| switch (c) {
                'n' => newline = false,
                'e' => escapes = true,
                'E' => escapes = false,
                else => {},
            };
            rest = rest[1..];
        }
    } else if (rest.len > 0 and std.mem.eql(u8, rest[0], "-n")) {
        newline = false;
        rest = rest[1..];
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (rest, 0..) |a, i| {
        if (i > 0) out.append(sh.allocator, ' ') catch return 1;
        if (!escapes) {
            out.appendSlice(sh.allocator, a) catch return 1;
            continue;
        }
        const go_on = unescapeInto(sh.allocator, a, &out, true) catch return 1;
        if (!go_on) {
            _ = sh.writeOut(out.items);
            return 0;
        }
    }
    if (newline) out.append(sh.allocator, '\n') catch return 1;
    return if (sh.writeOut(out.items)) 0 else 1;
}

pub fn printf(sh: *Shell, args: []const []const u8) i32 {
    if (args.len > 1 and std.mem.eql(u8, args[1], "-v")) {
        if (args.len < 3) return reg.usage(sh, "printf", "-v: option requires an argument");
        const name = args[2];
        var rest: std.ArrayList([]const u8) = .empty;
        defer rest.deinit(sh.allocator);
        rest.append(sh.allocator, args[0]) catch return 1;
        rest.appendSlice(sh.allocator, args[3..]) catch return 1;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        const st = printfInto(sh, rest.items, &out);
        if (std.mem.indexOfScalar(u8, name, '[')) |lb| {
            if (name[name.len - 1] == ']') {
                const base = name[0..lb];
                const idx = name[lb + 1 .. name.len - 1];
                const item = [_]Shell.ArrayInitItem{.{ .key = idx, .val = out.items }};
                sh.setArray(base, &item, true) catch {
                    if (sh.takeLastVarError()) |m| {
                        defer sh.allocator.free(m);
                        sh.errPrint("printf: {s}", .{m});
                    }
                    return 1;
                };
                return st;
            }
        }
        sh.setVar(name, out.items) catch {
            if (sh.takeLastVarError()) |m| {
                defer sh.allocator.free(m);
                sh.errPrint("printf: {s}", .{m});
            }
            return 1;
        };
        return st;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    const st = printfInto(sh, args, &out);
    _ = sh.writeOut(out.items);
    return st;
}

const FmtSpec = struct {
    left: bool = false,
    zero: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    width: usize = 0,
    precision: ?usize = null,
};

fn printfInto(sh: *Shell, args: []const []const u8, out: *std.ArrayList(u8)) i32 {
    const start: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 2 else 1;
    if (start >= args.len) return reg.usage(sh, "printf", "usage: printf format [arguments]");
    const fmt = args[start];
    var rest = args[start + 1 ..];
    var st: i32 = 0;

    while (true) {
        const consumed_before = rest.len;
        var i: usize = 0;
        while (i < fmt.len) {
            const ch = fmt[i];
            if (ch == '\\') {
                var j = i + 1;
                if (j < fmt.len and fmt[j] >= '0' and fmt[j] <= '7') {
                    while (j < fmt.len and j < i + 4 and fmt[j] >= '0' and fmt[j] <= '7') : (j += 1) {}
                } else {
                    j = @min(j + 1, fmt.len);
                }
                const go_on = unescapeInto(sh.allocator, fmt[i..j], out, false) catch return 1;
                if (!go_on) return st;
                i = j;
                continue;
            }
            if (ch != '%') {
                out.append(sh.allocator, ch) catch return 1;
                i += 1;
                continue;
            }
            i += 1;
            if (i < fmt.len and fmt[i] == '%') {
                out.append(sh.allocator, '%') catch return 1;
                i += 1;
                continue;
            }

            var spec: FmtSpec = .{};
            while (i < fmt.len) : (i += 1) {
                switch (fmt[i]) {
                    '-' => spec.left = true,
                    '0' => spec.zero = true,
                    '+' => spec.plus = true,
                    ' ' => spec.space = true,
                    '#' => spec.alt = true,
                    else => break,
                }
            }
            if (i < fmt.len and fmt[i] == '*') {
                const v: i64 = if (rest.len > 0) blk: {
                    const a = rest[0];
                    rest = rest[1..];
                    break :blk arith.parseNumber(a) orelse 0;
                } else 0;
                if (v < 0) {
                    spec.left = true;
                    spec.width = @intCast(-v);
                } else {
                    spec.width = @intCast(v);
                }
                i += 1;
            } else {
                const wstart = i;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {}
                if (i > wstart) spec.width = std.fmt.parseInt(usize, fmt[wstart..i], 10) catch 0;
            }
            if (i < fmt.len and fmt[i] == '.') {
                i += 1;
                if (i < fmt.len and fmt[i] == '*') {
                    const v: i64 = if (rest.len > 0) blk: {
                        const a = rest[0];
                        rest = rest[1..];
                        break :blk arith.parseNumber(a) orelse 0;
                    } else 0;
                    spec.precision = if (v < 0) null else @intCast(v);
                    i += 1;
                } else {
                    const pstart = i;
                    while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {}
                    spec.precision = if (i > pstart) (std.fmt.parseInt(usize, fmt[pstart..i], 10) catch 0) else 0;
                }
            }
            if (i >= fmt.len) break;
            const conv = fmt[i];
            i += 1;

            // `%(format)T`: the argument is a time (seconds since the epoch).
            if (conv == '(') {
                const close = std.mem.indexOfScalarPos(u8, fmt, i, ')') orelse {
                    sh.errPrint("printf: {s}: invalid time format", .{fmt});
                    return 1;
                };
                if (close + 1 >= fmt.len or fmt[close + 1] != 'T') {
                    sh.errPrint("printf: {s}: invalid time format", .{fmt});
                    return 1;
                }
                const fmt_sub = fmt[i..close];
                i = close + 2;
                const targ: []const u8 = if (rest.len > 0) blk: {
                    const a = rest[0];
                    rest = rest[1..];
                    break :blk a;
                } else "";
                appendTime(sh, out, spec, fmt_sub, targ) catch return 1;
                continue;
            }

            const arg_s: []const u8 = if (rest.len > 0) blk: {
                const a = rest[0];
                rest = rest[1..];
                break :blk a;
            } else "";

            switch (conv) {
                's' => appendPadded(sh.allocator, out, spec, arg_s) catch return 1,
                'q' => {
                    var q: std.ArrayList(u8) = .empty;
                    defer q.deinit(sh.allocator);
                    appendShellQuoted(sh.allocator, &q, arg_s) catch return 1;
                    appendPadded(sh.allocator, out, spec, q.items) catch return 1;
                },
                'b' => {
                    var tmp: std.ArrayList(u8) = .empty;
                    defer tmp.deinit(sh.allocator);
                    const go_on = unescapeInto(sh.allocator, arg_s, &tmp, true) catch return 1;
                    appendPadded(sh.allocator, out, spec, tmp.items) catch return 1;
                    if (!go_on) return st;
                },
                'c' => {
                    const slice: []const u8 = if (arg_s.len == 0) "\x00" else blk: {
                        const step = std.unicode.utf8ByteSequenceLength(arg_s[0]) catch 1;
                        const len = if (step <= arg_s.len and (std.unicode.utf8Decode(arg_s[0..step]) catch null) != null) step else 1;
                        break :blk arg_s[0..len];
                    };
                    appendPadded(sh.allocator, out, spec, slice) catch return 1;
                },
                'd', 'i', 'u', 'o', 'x', 'X' => {
                    var v: i64 = 0;
                    if (arg_s.len > 0) {
                        if (arg_s[0] == '\'' or arg_s[0] == '"') {
                            if (arg_s.len > 1) {
                                const tail = arg_s[1..];
                                const step = std.unicode.utf8ByteSequenceLength(tail[0]) catch 1;
                                if (step <= tail.len) {
                                    v = std.unicode.utf8Decode(tail[0..step]) catch tail[0];
                                } else {
                                    v = tail[0];
                                }
                            }
                        } else if (arith.parseNumber(arg_s)) |parsed| {
                            v = parsed;
                        } else {
                            sh.errPrint("printf: {s}: invalid number", .{arg_s});
                            st = 1;
                        }
                    }
                    appendFormattedInt(sh.allocator, out, spec, conv, v) catch return 1;
                },
                else => {
                    sh.errPrint("printf: %{c}: invalid directive", .{conv});
                    return 1;
                },
            }
        }
        if (rest.len == 0 or rest.len == consumed_before) break;
    }
    return st;
}

fn appendShellQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    if (s.len == 0) {
        try out.appendSlice(allocator, "''");
        return;
    }
    var needs_dollar = false;
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) {
            needs_dollar = true;
            break;
        }
    }
    if (needs_dollar) {
        try out.appendSlice(allocator, "$'");
        for (s) |c| {
            switch (c) {
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\t' => try out.appendSlice(allocator, "\\t"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\'' => try out.appendSlice(allocator, "\\'"),
                else => {
                    if (c < 0x20 or c == 0x7f) {
                        var obuf: [8]u8 = undefined;
                        const os = std.fmt.bufPrint(&obuf, "{o}", .{c}) catch "0";
                        try out.append(allocator, '\\');
                        try out.appendNTimes(allocator, '0', 3 - @min(os.len, 3));
                        try out.appendSlice(allocator, os);
                    } else {
                        try out.append(allocator, c);
                    }
                },
            }
        }
        try out.append(allocator, '\'');
        return;
    }
    // Match bash's %q: leave the characters it considers safe and prefix a
    // backslash to everything else.
    const safe = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789#~=:+-./@%_";
    for (s) |c| {
        if (std.mem.indexOfScalar(u8, safe, c) == null) {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, c);
    }
}

fn appendTime(
    sh: *Shell,
    out: *std.ArrayList(u8),
    spec: FmtSpec,
    format: []const u8,
    arg: []const u8,
) !void {
    var secs: i64 = sys.realtimeSec();
    if (arg.len > 0) {
        if (std.fmt.parseInt(i64, arg, 10)) |n| {
            if (n >= 0) secs = n;
        } else |_| {
            sh.errPrint("printf: {s}: invalid number", .{arg});
            return error.InvalidTime;
        }
    }
    if (format.len >= 512) {
        sh.errPrint("printf: time format too long", .{});
        return error.InvalidTime;
    }
    var fmt_buf: [512]u8 = undefined;
    @memcpy(fmt_buf[0..format.len], format);
    fmt_buf[format.len] = 0;

    var t: c_long = @intCast(secs);
    var tm: Tm = undefined;
    // `TZ` is special in bash: assigning it takes effect without `export`.
    // libc sees the process environment, which this shell does not update for
    // ordinary exports, so mirror the variable explicitly before tzset().
    if (sh.getVarSlice("TZ")) |tz| {
        var tzbuf: [256]u8 = undefined;
        if (tz.len < tzbuf.len) {
            @memcpy(tzbuf[0..tz.len], tz);
            tzbuf[tz.len] = 0;
            _ = setenv("TZ", @ptrCast(&tzbuf), 1);
        }
    } else {
        _ = unsetenv("TZ");
    }
    tzset();
    var buf: [1024]u8 = undefined;
    const n = if (localtime_r(&t, &tm) != null)
        strftime(&buf, buf.len, @ptrCast(&fmt_buf), &tm)
    else
        0;
    try appendPadded(sh.allocator, out, spec, buf[0..n]);
}

fn appendPadded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: FmtSpec, text: []const u8) !void {
    const sliced: []const u8 = if (s.precision) |p| text[0..@min(p, text.len)] else text;
    if (sliced.len >= s.width) {
        try out.appendSlice(allocator, sliced);
        return;
    }
    const fill = s.width - sliced.len;
    if (s.left) {
        try out.appendSlice(allocator, sliced);
        try out.appendNTimes(allocator, ' ', fill);
    } else {
        try out.appendNTimes(allocator, ' ', fill);
        try out.appendSlice(allocator, sliced);
    }
}

fn appendFormattedInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: FmtSpec, conv: u8, v: i64) !void {
    const signed = conv == 'd' or conv == 'i';
    const neg = signed and v < 0;
    const uval: u64 = @bitCast(v);
    const mag: u64 = if (neg) @as(u64, 0) -% uval else uval;

    var dbuf: [64]u8 = undefined;
    var digits: []const u8 = if (v == 0 and s.precision == 0) "" else switch (conv) {
        'o' => std.fmt.bufPrint(&dbuf, "{o}", .{uval}) catch unreachable,
        'x' => std.fmt.bufPrint(&dbuf, "{x}", .{uval}) catch unreachable,
        'X' => std.fmt.bufPrint(&dbuf, "{X}", .{uval}) catch unreachable,
        'u' => std.fmt.bufPrint(&dbuf, "{d}", .{uval}) catch unreachable,
        else => std.fmt.bufPrint(&dbuf, "{d}", .{mag}) catch unreachable,
    };

    var padded_digits: std.ArrayList(u8) = .empty;
    defer padded_digits.deinit(allocator);
    if (s.precision) |p| {
        if (digits.len < p) {
            try padded_digits.appendNTimes(allocator, '0', p - digits.len);
            try padded_digits.appendSlice(allocator, digits);
            digits = padded_digits.items;
        }
    }

    const prefix: []const u8 = if (neg)
        "-"
    else if (s.plus and signed)
        "+"
    else if (s.space and signed)
        " "
    else if (s.alt and conv == 'x' and v != 0)
        "0x"
    else if (s.alt and conv == 'X' and v != 0)
        "0X"
    else if (s.alt and conv == 'o' and (digits.len == 0 or digits[0] != '0'))
        "0"
    else
        "";

    const total = prefix.len + digits.len;
    if (total >= s.width) {
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, digits);
        return;
    }
    const fill = s.width - total;
    if (s.left) {
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, digits);
        try out.appendNTimes(allocator, ' ', fill);
    } else if (s.zero and s.precision == null) {
        try out.appendSlice(allocator, prefix);
        try out.appendNTimes(allocator, '0', fill);
        try out.appendSlice(allocator, digits);
    } else {
        try out.appendNTimes(allocator, ' ', fill);
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, digits);
    }
}

fn utf8IncompleteTail(data: []const u8) bool {
    var i: usize = 0;
    while (i < data.len) {
        const b = data[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const need = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + need > data.len) return true;
        _ = std.unicode.utf8Decode(data[i .. i + need]) catch {
            i += 1;
            continue;
        };
        i += need;
    }
    return false;
}

fn countUtf8OrRaw(data: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        n += 1;
        const step = std.unicode.utf8ByteSequenceLength(data[i]) catch 1;
        i += if (i + step <= data.len and (std.unicode.utf8Decode(data[i .. i + step]) catch null) != null) step else 1;
    }
    return n;
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn read(sh: *Shell, args: []const []const u8) i32 {
    var raw = false;
    var silent = false;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.allocator);
    var delim: u8 = '\n';
    var array_name: ?[]const u8 = null;
    var max_count: ?usize = null;
    var ignore_delim = false;
    var fd: i32 = 0;
    var prompt_text: ?[]const u8 = null;
    var timeout_ms: ?i64 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (names.items.len > 0 or a.len <= 1 or a[0] != '-') {
            names.append(sh.allocator, a) catch return 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            names.appendSlice(sh.allocator, args[i + 1 ..]) catch return 1;
            break;
        }
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            const c = a[k];
            switch (c) {
                'r' => raw = true,
                's' => silent = true,
                'd', 'a', 'p', 'n', 'N', 't', 'u' => {
                    const rest_flag = a[k + 1 ..];
                    const val: []const u8 = if (rest_flag.len > 0 or (c == 'd' and k + 1 < a.len))
                        rest_flag
                    else blk: {
                        i += 1;
                        if (i >= args.len) {
                            sh.errPrint("read: -{c}: option requires an argument", .{c});
                            return 2;
                        }
                        break :blk args[i];
                    };
                    switch (c) {
                        'd' => delim = if (val.len > 0) val[0] else 0,
                        'a' => array_name = val,
                        'p' => prompt_text = val,
                        'n' => {
                            max_count = std.fmt.parseInt(usize, val, 10) catch null;
                            ignore_delim = false;
                        },
                        'N' => {
                            max_count = std.fmt.parseInt(usize, val, 10) catch null;
                            ignore_delim = true;
                        },
                        't' => {
                            const secs = std.fmt.parseFloat(f64, val) catch {
                                sh.errPrint("read: {s}: invalid timeout specification", .{val});
                                return 2;
                            };
                            if (!std.math.isFinite(secs) or secs < 0.0) {
                                sh.errPrint("read: {s}: invalid timeout specification", .{val});
                                return 2;
                            }
                            timeout_ms = @intFromFloat(secs * 1000.0);
                        },
                        'u' => {
                            const n = std.fmt.parseInt(i32, val, 10) catch {
                                sh.errPrint("read: {s}: invalid file descriptor", .{val});
                                return 2;
                            };
                            if (n < 0) {
                                sh.errPrint("read: {s}: invalid file descriptor", .{val});
                                return 2;
                            }
                            fd = n;
                        },
                        else => {},
                    }
                    break;
                },
                else => {
                    sh.errPrint("read: -{c}: invalid option", .{c});
                    return 2;
                },
            }
        }
    }

    if (prompt_text) |p| {
        if (sys.isattyFd(fd)) sys.writeAll(2, p) catch {};
    }
    if (names.items.len == 0 and array_name == null) {
        names.append(sh.allocator, "REPLY") catch return 1;
    }
    if (timeout_ms != null and timeout_ms.? == 0) {
        var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const r = std.c.poll(&pfd, 1, 0);
        return if (r > 0 and (pfd[0].revents & (posix.POLL.IN | posix.POLL.HUP)) != 0) 0 else 1;
    }
    if (max_count != null and max_count.? == 0) return 0;

    var saved_term: ?posix.termios = null;
    if (silent and sys.isattyFd(fd)) {
        if (sys.tcGetAttr(fd)) |orig| {
            saved_term = orig;
            var t = orig;
            t.lflag.ECHO = false;
            t.lflag.ECHONL = false;
            sys.tcSetAttr(fd, t);
        }
    }
    defer if (saved_term) |orig| sys.tcSetAttr(fd, orig);

    const deadline: ?i64 = if (timeout_ms) |ms| nowMs() + ms else null;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(sh.allocator);
    var protected: std.ArrayList(bool) = .empty;
    defer protected.deinit(sh.allocator);

    var got_newline = false;
    var timed_out = false;
    var escape = false;
    var byte_buf: [1]u8 = undefined;

    while (true) {
        if (deadline) |dl| {
            const rem = dl - nowMs();
            if (rem <= 0) {
                timed_out = true;
                break;
            }
            const ms: i32 = @intCast(@min(rem, std.math.maxInt(i32)));
            var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const r = std.c.poll(&pfd, 1, ms);
            if (r == 0) {
                timed_out = true;
                break;
            }
            if (r < 0) {
                if (posix.errno(r) == .INTR) {
                    if (sh.opts.interactive and !traps.hasTrap(sh, @backingInt(std.c.SIG.INT)) and sys.takeSig(@backingInt(std.c.SIG.INT))) {
                        return 130;
                    }
                    traps.runPendingTraps(sh);
                    if (sh.flow != .normal) return sh.status;
                    continue;
                }
                break;
            }
        }
        const n = sys.readSome(fd, &byte_buf) catch |e| {
            if (e == error.Interrupted) {
                if (sh.opts.interactive and !traps.hasTrap(sh, @backingInt(std.c.SIG.INT)) and sys.takeSig(@backingInt(std.c.SIG.INT))) {
                    return 130;
                }
                traps.runPendingTraps(sh);
                if (sh.flow != .normal) return sh.status;
                continue;
            }
            break;
        };
        if (n == 0) break;
        const b = byte_buf[0];
        if (escape) {
            escape = false;
            if (b != '\n') {
                line.append(sh.allocator, b) catch return 1;
                protected.append(sh.allocator, true) catch return 1;
            }
            continue;
        }
        if (b == '\\' and !raw and !ignore_delim) {
            escape = true;
            continue;
        }
        if (!ignore_delim and b == delim) {
            got_newline = true;
            break;
        }
        line.append(sh.allocator, b) catch return 1;
        protected.append(sh.allocator, false) catch return 1;
        if (max_count) |m| {
            const reached = if (sh.isCLocale())
                line.items.len >= m
            else
                (!utf8IncompleteTail(line.items) and countUtf8OrRaw(line.items) >= m);
            if (reached) {
                got_newline = true;
                break;
            }
        }
    }

    const ifs = sh.ifsSlice();
    const isIfs = struct {
        fn f(l: []const u8, pr: []const bool, ifs_s: []const u8, idx: usize) bool {
            return !pr[idx] and std.mem.indexOfScalar(u8, ifs_s, l[idx]) != null;
        }
    }.f;
    const isWs = struct {
        fn f(l: []const u8, pr: []const bool, ifs_s: []const u8, idx: usize) bool {
            return isIfs(l, pr, ifs_s, idx) and (l[idx] == ' ' or l[idx] == '\t' or l[idx] == '\n');
        }
    }.f;

    var pos: usize = 0;
    while (pos < line.items.len and isWs(line.items, protected.items, ifs, pos)) : (pos += 1) {}

    if (array_name) |aname| {
        var fields: std.ArrayList(Shell.ArrayInitItem) = .empty;
        defer fields.deinit(sh.allocator);
        while (pos < line.items.len) {
            const start = pos;
            while (pos < line.items.len and !isIfs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
            fields.append(sh.allocator, .{ .key = null, .val = line.items[start..pos] }) catch return 1;
            while (pos < line.items.len and isWs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
            if (pos < line.items.len and isIfs(line.items, protected.items, ifs, pos)) {
                pos += 1;
                while (pos < line.items.len and isWs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
            }
        }
        sh.unsetVar(aname) catch {};
        sh.setArray(aname, fields.items, false) catch {
            if (sh.takeLastVarError()) |m| {
                defer sh.allocator.free(m);
                sh.errPrint("read: {s}", .{m});
            }
            return 2;
        };
        return if (timed_out) 142 else if (got_newline) 0 else 1;
    }

    var values: std.ArrayList([]const u8) = .empty;
    defer values.deinit(sh.allocator);
    for (0..names.items.len) |n_idx| {
        if (n_idx == names.items.len - 1) {
            var end = line.items.len;
            while (end > pos and isWs(line.items, protected.items, ifs, end - 1)) : (end -= 1) {}
            if (end > pos and isIfs(line.items, protected.items, ifs, end - 1) and !isWs(line.items, protected.items, ifs, end - 1)) {
                var has_earlier = false;
                for (pos..end - 1) |k| {
                    if (isIfs(line.items, protected.items, ifs, k) and !isWs(line.items, protected.items, ifs, k)) {
                        has_earlier = true;
                        break;
                    }
                }
                if (!has_earlier) {
                    end -= 1;
                    while (end > pos and isWs(line.items, protected.items, ifs, end - 1)) : (end -= 1) {}
                }
            }
            values.append(sh.allocator, line.items[pos..end]) catch return 1;
            break;
        }
        const start = pos;
        while (pos < line.items.len and !isIfs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
        values.append(sh.allocator, line.items[start..pos]) catch return 1;
        while (pos < line.items.len and isWs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
        if (pos < line.items.len and isIfs(line.items, protected.items, ifs, pos)) {
            pos += 1;
            while (pos < line.items.len and isWs(line.items, protected.items, ifs, pos)) : (pos += 1) {}
        }
    }

    for (names.items, 0..) |name, n_idx| {
        const v = if (n_idx < values.items.len) values.items[n_idx] else "";
        sh.setVar(name, v) catch {
            if (sh.takeLastVarError()) |m| {
                defer sh.allocator.free(m);
                sh.errPrint("read: {s}", .{m});
            }
            return 2;
        };
    }
    return if (timed_out) 142 else if (got_newline) 0 else 1;
}

pub fn mapfile(sh: *Shell, args: []const []const u8) i32 {
    var trim = false;
    var delim: u8 = '\n';
    var count: usize = 0;
    var skip: usize = 0;
    var fd: i32 = 0;
    var origin: ?usize = null;
    var name: []const u8 = "MAPFILE";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            if (i + 1 < args.len) name = args[i + 1];
            break;
        }
        if (a.len <= 1 or a[0] != '-') {
            name = a;
            break;
        }
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            const c = a[k];
            switch (c) {
                't' => trim = true,
                'd', 'n', 's', 'u', 'C', 'c', 'O' => {
                    const rest_flag = a[k + 1 ..];
                    const v: []const u8 = if (rest_flag.len > 0 or (c == 'd' and k + 1 < a.len))
                        rest_flag
                    else blk: {
                        i += 1;
                        if (i >= args.len) {
                            sh.errPrint("{s}: -{c}: option requires an argument", .{ args[0], c });
                            return 2;
                        }
                        break :blk args[i];
                    };
                    switch (c) {
                        'd' => delim = if (v.len > 0) v[0] else 0,
                        'n' => count = std.fmt.parseInt(usize, v, 10) catch 0,
                        's' => skip = std.fmt.parseInt(usize, v, 10) catch 0,
                        'u' => {
                            const n = std.fmt.parseInt(i32, v, 10) catch {
                                sh.errPrint("{s}: {s}: invalid file descriptor", .{ args[0], v });
                                return 2;
                            };
                            if (n < 0) {
                                sh.errPrint("{s}: {s}: invalid file descriptor", .{ args[0], v });
                                return 2;
                            }
                            fd = n;
                        },
                        'O' => origin = std.fmt.parseInt(usize, v, 10) catch 0,
                        else => {},
                    }
                    break;
                },
                else => {
                    sh.errPrint("{s}: -{c}: invalid option", .{ args[0], c });
                    return 2;
                },
            }
        }
    }

    var arena = std.heap.ArenaAllocator.init(sh.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var items: std.ArrayList(Shell.ArrayInitItem) = .empty;
    var idx: usize = origin orelse 0;
    var n: usize = 0;
    var line: std.ArrayList(u8) = .empty;
    var byte_buf: [1]u8 = undefined;

    while (true) {
        if (count > 0 and items.items.len >= count) break;
        const r = sys.readSome(fd, &byte_buf) catch |e| {
            if (e == error.Interrupted) continue;
            break;
        };
        if (r == 0) {
            if (line.items.len > 0 and n >= skip) {
                const kstr = std.fmt.allocPrint(aa, "{d}", .{idx}) catch return 1;
                const val = aa.dupe(u8, line.items) catch return 1;
                items.append(aa, .{ .key = kstr, .val = val }) catch return 1;
            }
            break;
        }
        const b = byte_buf[0];
        if (b == delim) {
            if (!trim) line.append(aa, b) catch return 1;
            if (n >= skip) {
                const kstr = std.fmt.allocPrint(aa, "{d}", .{idx}) catch return 1;
                const val = aa.dupe(u8, line.items) catch return 1;
                items.append(aa, .{ .key = kstr, .val = val }) catch return 1;
                idx += 1;
            }
            n += 1;
            line.clearRetainingCapacity();
        } else {
            line.append(aa, b) catch return 1;
        }
    }

    const append = origin != null;
    if (!append) sh.unsetVar(name) catch {};
    sh.setArray(name, items.items, append) catch {
        if (sh.takeLastVarError()) |m| {
            defer sh.allocator.free(m);
            sh.errPrint("{s}: {s}", .{ args[0], m });
        }
        return 1;
    };
    return 0;
}
