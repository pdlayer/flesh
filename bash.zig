//! Bash extensions: `[[ ... ]]`, brace expansion, `${v:o:l}`, `${v/pat/rep}`,
//! case conversion, `@Q/@U/@u/@L`, process substitution `<(...)` / `>(...)`.

const std = @import("std");
const ast = @import("ast.zig");
const pattern = @import("pattern.zig");
const regex = @import("regex.zig");
const arith = @import("arith.zig");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const expand = @import("expand.zig");
const exec = @import("exec.zig");
const Shell = shell_mod.Shell;

pub const ExpandError = expand.ExpandError;

pub fn evalCond(sh: *Shell, e: *const ast.CondExpr, err_out: *?[]u8) ExpandError!bool {
    switch (e.*) {
        .@"and" => |x| return (try evalCond(sh, x.lhs, err_out)) and (try evalCond(sh, x.rhs, err_out)),
        .@"or" => |x| return (try evalCond(sh, x.lhs, err_out)) or (try evalCond(sh, x.rhs, err_out)),
        .not => |x| return !(try evalCond(sh, x, err_out)),
        .word => |w| {
            const s = try expand.expandString(sh, sh.allocator, w, err_out);
            defer sh.allocator.free(s);
            return s.len > 0;
        },
        .unary => |u| {
            const s = try expand.expandString(sh, sh.allocator, u.word, err_out);
            defer sh.allocator.free(s);
            return condUnary(sh, u.op, s, err_out);
        },
        .binary => |b| {
            const lhs = try expand.expandString(sh, sh.allocator, b.lhs, err_out);
            defer sh.allocator.free(lhs);
            if (std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "=") or std.mem.eql(u8, b.op, "!=")) {
                const pat = try expand.expandPattern(sh, sh.allocator, b.rhs, err_out);
                defer sh.allocator.free(pat);
                var mo = sh.opts.matchOpts(true);
                mo.extglob = true;
                const matched = pattern.matchesWith(sh.allocator, pat, lhs, mo);
                return matched == !std.mem.eql(u8, b.op, "!=");
            }
            if (std.mem.eql(u8, b.op, "=~")) {
                const re_str = try expand.expandRegex(sh, sh.allocator, b.rhs, err_out);
                defer sh.allocator.free(re_str);
                var re = regex.Regex.compile(sh.allocator, re_str) catch {
                    err_out.* = try std.fmt.allocPrint(sh.allocator, "=~: {s}: invalid regex", .{re_str});
                    return error.ExpandFailed;
                };
                defer re.deinit();
                if (try re.capturesNocase(sh.allocator, lhs, sh.opts.nocasematch)) |caps| {
                    defer regex.freeCaptures(sh.allocator, caps);
                    var items = try sh.allocator.alloc(Shell.ArrayInitItem, caps.len);
                    defer sh.allocator.free(items);
                    for (caps, 0..) |c, i| {
                        items[i] = .{ .key = null, .val = c orelse "" };
                    }
                    sh.setArray("BASH_REMATCH", items, false) catch {};
                    return true;
                } else {
                    sh.setArray("BASH_REMATCH", &.{}, false) catch {};
                    return false;
                }
            }
            if (std.mem.eql(u8, b.op, "<")) {
                const rhs = try expand.expandString(sh, sh.allocator, b.rhs, err_out);
                defer sh.allocator.free(rhs);
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
            if (std.mem.eql(u8, b.op, ">")) {
                const rhs = try expand.expandString(sh, sh.allocator, b.rhs, err_out);
                defer sh.allocator.free(rhs);
                return std.mem.order(u8, lhs, rhs) == .gt;
            }
            if (std.mem.eql(u8, b.op, "-nt") or std.mem.eql(u8, b.op, "-ot") or std.mem.eql(u8, b.op, "-ef")) {
                const rhs = try expand.expandString(sh, sh.allocator, b.rhs, err_out);
                defer sh.allocator.free(rhs);
                return fileBinary(sh.allocator, lhs, b.op, rhs);
            }
            const rhs = try expand.expandString(sh, sh.allocator, b.rhs, err_out);
            defer sh.allocator.free(rhs);
            const x = arith.eval(sh, lhs, err_out) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.ExpandFailed;
            };
            const y = arith.eval(sh, rhs, err_out) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.ExpandFailed;
            };
            if (std.mem.eql(u8, b.op, "-eq")) return x == y;
            if (std.mem.eql(u8, b.op, "-ne")) return x != y;
            if (std.mem.eql(u8, b.op, "-lt")) return x < y;
            if (std.mem.eql(u8, b.op, "-le")) return x <= y;
            if (std.mem.eql(u8, b.op, "-gt")) return x > y;
            if (std.mem.eql(u8, b.op, "-ge")) return x >= y;
            err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: unknown operator", .{b.op});
            return error.ExpandFailed;
        },
    }
}

fn condUnary(sh: *Shell, op: []const u8, s: []const u8, err_out: *?[]u8) ExpandError!bool {
    const a = sh.allocator;
    if (std.mem.eql(u8, op, "-n")) return s.len > 0;
    if (std.mem.eql(u8, op, "-z")) return s.len == 0;
    if (std.mem.eql(u8, op, "-v")) {
        if (std.mem.indexOfScalar(u8, s, '[')) |lb| {
            const n = s[0..lb];
            const rest = s[lb + 1 ..];
            if (rest.len > 0 and rest[rest.len - 1] == ']') {
                const k = rest[0 .. rest.len - 1];
                if (std.mem.eql(u8, k, "@") or std.mem.eql(u8, k, "*")) {
                    const vals = try sh.arrayValues(a, n);
                    defer {
                        for (vals) |v| a.free(v);
                        a.free(vals);
                    }
                    return vals.len > 0;
                }
                if (sh.isAssoc(n)) {
                    const got = try sh.arrayGetAlloc(a, n, k);
                    defer if (got) |g| a.free(g);
                    return got != null;
                }
                var aerr: ?[]u8 = null;
                const iv = arith.eval(sh, k, &aerr) catch {
                    if (aerr) |m| a.free(m);
                    return false;
                };
                var kbuf: [32]u8 = undefined;
                const ks = std.fmt.bufPrint(&kbuf, "{d}", .{iv}) catch return false;
                const got = try sh.arrayGetAlloc(a, n, ks);
                defer if (got) |g| a.free(g);
                return got != null;
            }
            return false;
        }
        return if (sh.getVarPtr(s)) |v| v.isSet() else false;
    }
    if (std.mem.eql(u8, op, "-o")) return sh.opts.get(s) orelse false;
    if (std.mem.eql(u8, op, "-a") or std.mem.eql(u8, op, "-e")) return sys.statPath(a, s) != null;
    if (std.mem.eql(u8, op, "-f")) return sys.isFile(a, s);
    if (std.mem.eql(u8, op, "-d")) return sys.isDir(a, s);
    if (std.mem.eql(u8, op, "-b")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFBLK;
    }
    if (std.mem.eql(u8, op, "-c")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFCHR;
    }
    if (std.mem.eql(u8, op, "-p")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFIFO;
    }
    if (std.mem.eql(u8, op, "-S")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFSOCK;
    }
    if (std.mem.eql(u8, op, "-h") or std.mem.eql(u8, op, "-L")) {
        const st = sys.lstatPath(a, s) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFLNK;
    }
    if (std.mem.eql(u8, op, "-s")) {
        const st = sys.statPath(a, s) orelse return false;
        return st.size > 0;
    }
    if (std.mem.eql(u8, op, "-g")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & 0o2000) != 0;
    }
    if (std.mem.eql(u8, op, "-u")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & 0o4000) != 0;
    }
    if (std.mem.eql(u8, op, "-k")) {
        const st = sys.statPath(a, s) orelse return false;
        return (st.mode & 0o1000) != 0;
    }
    if (std.mem.eql(u8, op, "-O")) {
        const st = sys.statPath(a, s) orelse return false;
        return st.uid == sys.geteuid();
    }
    if (std.mem.eql(u8, op, "-G")) {
        const st = sys.statPath(a, s) orelse return false;
        return st.gid == sys.getegid();
    }
    if (std.mem.eql(u8, op, "-N")) {
        const st = sys.statPath(a, s) orelse return false;
        return st.mtime.sec >= st.atime.sec;
    }
    if (std.mem.eql(u8, op, "-r")) return sys.accessPath(a, s, 4);
    if (std.mem.eql(u8, op, "-w")) return sys.accessPath(a, s, 2);
    if (std.mem.eql(u8, op, "-x")) return sys.accessPath(a, s, 1);
    if (std.mem.eql(u8, op, "-t")) {
        const fd = std.fmt.parseInt(i32, s, 10) catch return false;
        return sys.isattyFd(fd);
    }
    err_out.* = try std.fmt.allocPrint(a, "{s}: unknown operator", .{op});
    return error.ExpandFailed;
}

fn fileBinary(allocator: std.mem.Allocator, a: []const u8, op: []const u8, b: []const u8) bool {
    const sa = sys.statPath(allocator, a);
    const sb = sys.statPath(allocator, b);
    if (std.mem.eql(u8, op, "-nt")) {
        if (sa == null) return false;
        if (sb == null) return true;
        if (sa.?.mtime.sec != sb.?.mtime.sec) return sa.?.mtime.sec > sb.?.mtime.sec;
        return sa.?.mtime.nsec > sb.?.mtime.nsec;
    }
    if (std.mem.eql(u8, op, "-ot")) {
        if (sb == null) return false;
        if (sa == null) return true;
        if (sa.?.mtime.sec != sb.?.mtime.sec) return sa.?.mtime.sec < sb.?.mtime.sec;
        return sa.?.mtime.nsec < sb.?.mtime.nsec;
    }
    // -ef
    if (sa == null or sb == null) return false;
    return sa.?.dev_major == sb.?.dev_major and sa.?.dev_minor == sb.?.dev_minor and sa.?.ino == sb.?.ino;
}

// --- Process substitution ---

pub fn procSubst(sh: *Shell, allocator: std.mem.Allocator, output: bool, prog: ast.Program) ![]u8 {
    const p = sys.pipe() catch return try allocator.dupe(u8, "");
    const pid = sys.fork() catch {
        sys.close(p.r);
        sys.close(p.w);
        return try allocator.dupe(u8, "");
    };
    if (pid == 0) {
        sh.enterChild();
        if (output) {
            sys.dup2(p.r, 0) catch {};
        } else {
            sys.dup2(p.w, 1) catch {};
        }
        sys.close(p.r);
        sys.close(p.w);
        _ = exec.runProgram(sh, prog);
        sh.exitChild();
    }
    const keep = if (output) p.w else p.r;
    const other = if (output) p.r else p.w;
    sys.close(other);
    _ = std.c.fcntl(keep, std.c.F.SETFD, @as(c_int, 0));
    try sh.procsubst_fds.append(sh.allocator, keep);
    try sh.procsubst_pids.append(sh.allocator, pid);
    return try std.fmt.allocPrint(allocator, "/dev/fd/{d}", .{keep});
}

pub fn closeProcsubstSince(sh: *Shell, fd_mark: usize, pid_mark: usize) void {
    for (sh.procsubst_fds.items[fd_mark..]) |fd| sys.close(fd);
    sh.procsubst_fds.shrinkRetainingCapacity(fd_mark);
    for (sh.procsubst_pids.items[pid_mark..]) |pid| _ = sys.waitPid(pid);
    sh.procsubst_pids.shrinkRetainingCapacity(pid_mark);
}

// --- Brace expansion ---

pub fn braceExpand(arena: std.mem.Allocator, w: ast.Word) std.mem.Allocator.Error![]ast.Word {
    if (try expandWordBraces(arena, w)) |expanded| {
        var out: std.ArrayList(ast.Word) = .empty;
        for (expanded) |nw| {
            const sub = try braceExpand(arena, nw);
            try out.appendSlice(arena, sub);
        }
        return try out.toOwnedSlice(arena);
    }
    const single = try arena.alloc(ast.Word, 1);
    single[0] = w;
    return single;
}

fn expandWordBraces(arena: std.mem.Allocator, w: ast.Word) !?[]ast.Word {
    for (w.parts, 0..) |part, open_pi| {
        const open_s = switch (part) {
            .literal => |s| s,
            else => continue,
        };
        for (open_s, 0..) |ch, open_bi| {
            if (ch != '{') continue;
            var depth: usize = 0;
            var alts: std.ArrayList([]ast.WordPart) = .empty;
            var cur: std.ArrayList(ast.WordPart) = .empty;
            var found_close: ?struct { pi: usize, bi: usize } = null;

            var pi = open_pi;
            var start_in_part = open_bi + 1;
            scan: while (pi < w.parts.len) : ({
                pi += 1;
                start_in_part = 0;
            }) {
                switch (w.parts[pi]) {
                    .literal => |s| {
                        var seg_start = start_in_part;
                        var bi = start_in_part;
                        while (bi < s.len) : (bi += 1) {
                            switch (s[bi]) {
                                '{' => depth += 1,
                                ',' => if (depth == 0) {
                                    if (bi > seg_start) {
                                        try cur.append(arena, .{ .literal = s[seg_start..bi] });
                                    }
                                    try alts.append(arena, try cur.toOwnedSlice(arena));
                                    seg_start = bi + 1;
                                },
                                '}' => if (depth == 0) {
                                    if (bi > seg_start) {
                                        try cur.append(arena, .{ .literal = s[seg_start..bi] });
                                    }
                                    try alts.append(arena, try cur.toOwnedSlice(arena));
                                    found_close = .{ .pi = pi, .bi = bi };
                                    break :scan;
                                } else {
                                    depth -= 1;
                                },
                                else => {},
                            }
                        }
                        if (seg_start < s.len) {
                            try cur.append(arena, .{ .literal = s[seg_start..] });
                        }
                    },
                    else => |other| try cur.append(arena, other),
                }
            }

            const fc = found_close orelse continue;

            var expanded_alts: [][]ast.WordPart = undefined;
            if (alts.items.len >= 2) {
                expanded_alts = alts.items;
            } else if (alts.items.len == 1 and alts.items[0].len == 1 and alts.items[0][0] == .literal) {
                const seq = (try sequence(arena, alts.items[0][0].literal)) orelse continue;
                expanded_alts = try arena.alloc([]ast.WordPart, seq.len);
                for (seq, 0..) |item, i| {
                    const p = try arena.alloc(ast.WordPart, 1);
                    p[0] = .{ .literal = item };
                    expanded_alts[i] = p;
                }
            } else continue;

            var prefix: std.ArrayList(ast.WordPart) = .empty;
            try prefix.appendSlice(arena, w.parts[0..open_pi]);
            if (open_bi > 0) try prefix.append(arena, .{ .literal = open_s[0..open_bi] });

            var suffix: std.ArrayList(ast.WordPart) = .empty;
            switch (w.parts[fc.pi]) {
                .literal => |cs| {
                    if (fc.bi + 1 < cs.len) try suffix.append(arena, .{ .literal = cs[fc.bi + 1 ..] });
                },
                else => {},
            }
            try suffix.appendSlice(arena, w.parts[fc.pi + 1 ..]);

            const out = try arena.alloc(ast.Word, expanded_alts.len);
            for (expanded_alts, 0..) |alt, i| {
                var parts: std.ArrayList(ast.WordPart) = .empty;
                try parts.appendSlice(arena, prefix.items);
                try parts.appendSlice(arena, alt);
                try parts.appendSlice(arena, suffix.items);
                out[i] = .{ .parts = try parts.toOwnedSlice(arena), .span = w.span };
            }
            return out;
        }
    }
    return null;
}

fn sequence(arena: std.mem.Allocator, s: []const u8) !?[][]const u8 {
    const first_dots = std.mem.indexOf(u8, s, "..") orelse return null;
    const p0 = s[0..first_dots];
    const rest = s[first_dots + 2 ..];
    var p1: []const u8 = rest;
    var p2: ?[]const u8 = null;
    if (std.mem.indexOf(u8, rest, "..")) |second_dots| {
        p1 = rest[0..second_dots];
        const after = rest[second_dots + 2 ..];
        if (std.mem.indexOf(u8, after, "..") != null) return null;
        p2 = after;
    }
    const step: i64 = if (p2) |st| blk: {
        const parsed = std.fmt.parseInt(i64, st, 10) catch return null;
        const abs_val: i64 = if (parsed < 0) -parsed else parsed;
        break :blk @max(abs_val, 1);
    } else 1;

    if (std.fmt.parseInt(i64, p0, 10)) |a| {
        if (std.fmt.parseInt(i64, p1, 10)) |b| {
            var pad: usize = 0;
            for ([_][]const u8{ p0, p1 }) |part| {
                const stripped = if (part.len > 0 and part[0] == '-') part[1..] else part;
                if (stripped.len > 1 and stripped[0] == '0') {
                    pad = @max(pad, part.len);
                }
            }
            var out: std.ArrayList([]const u8) = .empty;
            var x = a;
            while (true) {
                const item = if (pad > 0) try formatZeroPadded(arena, x, pad) else try std.fmt.allocPrint(arena, "{d}", .{x});
                try out.append(arena, item);
                if (x == b or out.items.len > 100_000) break;
                if (a < b) {
                    x += step;
                    if (x > b) break;
                } else {
                    x -= step;
                    if (x < b) break;
                }
            }
            return try out.toOwnedSlice(arena);
        } else |_| {}
    } else |_| {}

    if (p0.len == 1 and p1.len == 1 and std.ascii.isAlphabetic(p0[0]) and std.ascii.isAlphabetic(p1[0])) {
        const a: i64 = p0[0];
        const b: i64 = p1[0];
        var out: std.ArrayList([]const u8) = .empty;
        var x = a;
        while (true) {
            const ch: u8 = @intCast(x);
            try out.append(arena, try arena.dupe(u8, &.{ch}));
            if (x == b) break;
            x += if (a < b) step else -step;
            if ((a < b and x > b) or (a > b and x < b)) break;
        }
        return try out.toOwnedSlice(arena);
    }
    return null;
}

fn formatZeroPadded(allocator: std.mem.Allocator, x: i64, width: usize) ![]u8 {
    var num_buf: [32]u8 = undefined;
    const neg = x < 0;
    const mag: u64 = if (neg) @intCast(-x) else @intCast(x);
    const digits = std.fmt.bufPrint(&num_buf, "{d}", .{mag}) catch unreachable;
    const total = @max(width, digits.len + @as(usize, if (neg) 1 else 0));
    var out = try allocator.alloc(u8, total);
    var pos: usize = 0;
    if (neg) {
        out[0] = '-';
        pos = 1;
    }
    const zeros = total - pos - digits.len;
    @memset(out[pos .. pos + zeros], '0');
    @memcpy(out[pos + zeros ..], digits);
    return out;
}

// --- Parameter transforms: replace, case, @Q/@U/@u/@L, substring ---

fn charBoundaries(allocator: std.mem.Allocator, s: []const u8) ![]usize {
    var b: std.ArrayList(usize) = .empty;
    errdefer b.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        try b.append(allocator, i);
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + step <= s.len and (std.unicode.utf8Decode(s[i .. i + step]) catch null) != null) step else 1;
    }
    try b.append(allocator, s.len);
    return try b.toOwnedSlice(allocator);
}

pub fn replace(allocator: std.mem.Allocator, v: []const u8, pat: []const u8, with: []const u8, mode: ast.ReplaceMode, mo: pattern.MatchOpts) ![]u8 {
    if (pat.len == 0) return try allocator.dupe(u8, v);
    const b = try charBoundaries(allocator, v);
    defer allocator.free(b);

    switch (mode) {
        .prefix => {
            var idx = b.len;
            while (idx > 0) {
                idx -= 1;
                const j = b[idx];
                if (pattern.matchesWith(allocator, pat, v[0..j], mo)) {
                    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ with, v[j..] });
                }
            }
            return try allocator.dupe(u8, v);
        },
        .suffix => {
            for (b) |i| {
                if (pattern.matchesWith(allocator, pat, v[i..], mo)) {
                    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ v[0..i], with });
                }
            }
            return try allocator.dupe(u8, v);
        },
        .first, .all => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            var k: usize = 0;
            while (k < b.len) {
                const i = b[k];
                var hit: ?usize = null;
                var idx = b.len;
                while (idx > k) {
                    idx -= 1;
                    const j = b[idx];
                    if (pattern.matchesWith(allocator, pat, v[i..j], mo)) {
                        hit = j;
                        break;
                    }
                }
                if (hit == null and pattern.matchesWith(allocator, pat, v[i..i], mo)) {
                    hit = i;
                }
                if (hit) |j| {
                    try out.appendSlice(allocator, with);
                    if (mode == .first) {
                        try out.appendSlice(allocator, v[j..]);
                        return try out.toOwnedSlice(allocator);
                    }
                    if (j == i) {
                        if (k + 1 < b.len) try out.appendSlice(allocator, v[i..b[k + 1]]);
                        k += 1;
                    } else {
                        while (k < b.len and b[k] < j) : (k += 1) {}
                    }
                } else {
                    if (k + 1 < b.len) try out.appendSlice(allocator, v[i..b[k + 1]]);
                    k += 1;
                }
            }
            return try out.toOwnedSlice(allocator);
        },
    }
}

pub fn changeCase(allocator: std.mem.Allocator, v: []const u8, upper: bool, all: bool) ![]u8 {
    const out = try allocator.dupe(u8, v);
    if (out.len == 0) return out;
    if (all) {
        for (out) |*c| c.* = if (upper) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
    } else {
        out[0] = if (upper) std.ascii.toUpper(out[0]) else std.ascii.toLower(out[0]);
    }
    return out;
}

pub fn transform(allocator: std.mem.Allocator, v: []const u8, op: u8) ![]u8 {
    return switch (op) {
        'Q' => quoteValue(allocator, v),
        'U' => changeCase(allocator, v, true, true),
        'u' => changeCase(allocator, v, true, false),
        'L' => changeCase(allocator, v, false, true),
        else => allocator.dupe(u8, v),
    };
}

pub fn quoteValue(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var has_ctrl = false;
    for (s) |b| {
        if (b < 0x20 or b == 0x7f) {
            has_ctrl = true;
            break;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (has_ctrl) {
        try out.appendSlice(allocator, "$'");
        for (s) |b| {
            switch (b) {
                '\'' => try out.appendSlice(allocator, "\\'"),
                '\\' => try out.appendSlice(allocator, "\\\\"),
                0x07 => try out.appendSlice(allocator, "\\a"),
                0x08 => try out.appendSlice(allocator, "\\b"),
                0x1b => try out.appendSlice(allocator, "\\E"),
                0x0c => try out.appendSlice(allocator, "\\f"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '\t' => try out.appendSlice(allocator, "\\t"),
                0x0b => try out.appendSlice(allocator, "\\v"),
                else => {
                    if (b < 0x20 or b == 0x7f) {
                        var oct: [4]u8 = undefined;
                        oct[0] = '\\';
                        oct[1] = '0' + ((b >> 6) & 7);
                        oct[2] = '0' + ((b >> 3) & 7);
                        oct[3] = '0' + (b & 7);
                        try out.appendSlice(allocator, &oct);
                    } else {
                        try out.append(allocator, b);
                    }
                },
            }
        }
        try out.append(allocator, '\'');
    } else {
        try out.append(allocator, '\'');
        for (s) |b| {
            if (b == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, b);
            }
        }
        try out.append(allocator, '\'');
    }
    return try out.toOwnedSlice(allocator);
}

pub const SliceRange = struct { start: usize, end: usize };

pub fn substringRange(len: usize, offset: i64, length: ?i64) SliceRange {
    const n: i64 = @intCast(len);
    const start: i64 = if (offset < 0) blk: {
        const s = n + offset;
        if (s < 0) return .{ .start = 0, .end = 0 };
        break :blk s;
    } else @min(offset, n);
    const end: i64 = if (length) |l|
        (if (l < 0) @max(n + l, start) else @min(start + l, n))
    else
        n;
    return .{ .start = @intCast(start), .end = @intCast(end) };
}

test "bash replace and case" {
    const a = std.testing.allocator;
    const r1 = try replace(a, "hello world", "o", "0", .all, .{});
    defer a.free(r1);
    try std.testing.expectEqualStrings("hell0 w0rld", r1);

    const r2 = try replace(a, "hello world", "o", "0", .first, .{});
    defer a.free(r2);
    try std.testing.expectEqualStrings("hell0 world", r2);

    const r3 = try replace(a, "hello", "h*l", "J", .prefix, .{});
    defer a.free(r3);
    try std.testing.expectEqualStrings("Jo", r3);

    const r4 = try replace(a, "file.tar.gz", ".*", "", .suffix, .{});
    defer a.free(r4);
    try std.testing.expectEqualStrings("file", r4);

    const c1 = try changeCase(a, "hello", true, false);
    defer a.free(c1);
    try std.testing.expectEqualStrings("Hello", c1);

    const sr = substringRange(4, -2, null);
    try std.testing.expectEqual(@as(usize, 2), sr.start);
    try std.testing.expectEqual(@as(usize, 4), sr.end);
}
