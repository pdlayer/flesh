//! Word expansion: tilde, parameters, command substitution, arithmetic,
//! field splitting, pathname expansion, and quote removal.

const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const pattern = @import("pattern.zig");
const regex = @import("regex.zig");
const arith = @import("arith.zig");
const bash = @import("bash.zig");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const exec = @import("exec.zig");
const Shell = shell_mod.Shell;

extern "c" fn alarm(seconds: c_uint) c_uint;

pub const ExpandError = error{
    ExpandFailed,
    OutOfMemory,
};

const Ch = struct {
    b: u8,
    quoted: bool,
    split: bool,
};

const Piece = union(enum) {
    ch: Ch,
    /// Boundary between positional parameters in `$@` / `${a[@]}`.
    @"break",
    /// The field exists even if empty (e.g. `""`).
    live,
};

const Buf = struct {
    pieces: std.ArrayList(Piece) = .empty,

    fn deinit(self: *Buf, allocator: std.mem.Allocator) void {
        self.pieces.deinit(allocator);
    }

    fn pushBytes(self: *Buf, allocator: std.mem.Allocator, s: []const u8, quoted: bool, split: bool) !void {
        try self.pieces.ensureUnusedCapacity(allocator, s.len);
        for (s) |b| {
            self.pieces.appendAssumeCapacity(.{ .ch = .{ .b = b, .quoted = quoted, .split = split } });
        }
    }
};

pub fn expandWords(sh: *Shell, allocator: std.mem.Allocator, words: []const ast.Word, err_out: *?[]u8) ExpandError![][]u8 {
    err_out.* = null;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    for (words) |w| {
        if (sh.opts.brace) {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const expanded = try bash.braceExpand(arena.allocator(), w);
            for (expanded) |bw| {
                const fields = try expandFields(sh, allocator, bw, err_out);
                defer allocator.free(fields);
                try out.appendSlice(allocator, fields);
            }
        } else {
            const fields = try expandFields(sh, allocator, w, err_out);
            defer allocator.free(fields);
            try out.appendSlice(allocator, fields);
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn expandFields(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError![][]u8 {
    var buf: Buf = .{};
    defer buf.deinit(allocator);
    try expandParts(sh, allocator, w.parts, false, false, true, false, &buf, err_out);

    const fields = try splitFields(sh, allocator, buf.pieces.items);
    defer {
        for (fields) |f| allocator.free(f);
        allocator.free(fields);
    }

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    for (fields) |f| {
        const extglob = sh.opts.extglob;
        var has_glob = false;
        if (!sh.opts.noglob) {
            for (f, 0..) |ch, i| {
                if (!ch.quoted) {
                    if (ch.b == '*' or ch.b == '?' or ch.b == '[') {
                        has_glob = true;
                        break;
                    }
                    if (extglob and (ch.b == '+' or ch.b == '@' or ch.b == '!') and
                        i + 1 < f.len and f[i + 1].b == '(' and !f[i + 1].quoted)
                    {
                        has_glob = true;
                        break;
                    }
                }
            }
        }
        if (has_glob) {
            const pat = try toPattern(allocator, f);
            defer allocator.free(pat);
            const found = try pattern.globWith(allocator, pat, sh.opts.globOpts());
            if (found.len > 0) {
                try out.appendSlice(allocator, found);
                allocator.free(found);
                continue;
            }
            allocator.free(found);
            if (sh.opts.failglob) {
                sh.glob_failed = true;
                const raw = try chsToBytes(allocator, f);
                defer allocator.free(raw);
                err_out.* = try std.fmt.allocPrint(allocator, "no match: {s}", .{raw});
                return error.ExpandFailed;
            }
            if (sh.opts.nullglob) continue;
        }
        try out.append(allocator, try chsToBytes(allocator, f));
    }
    return try out.toOwnedSlice(allocator);
}

pub fn expandString(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError![]u8 {
    var buf: Buf = .{};
    defer buf.deinit(allocator);
    try expandParts(sh, allocator, w.parts, false, false, true, false, &buf, err_out);
    const sep = ifsSep(sh);
    return try joinPieces(allocator, buf.pieces.items, sep);
}

pub fn expandAssignmentString(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError![]u8 {
    var buf: Buf = .{};
    defer buf.deinit(allocator);
    try expandParts(sh, allocator, w.parts, false, false, true, true, &buf, err_out);
    const sep = ifsSep(sh);
    return try joinPieces(allocator, buf.pieces.items, sep);
}

pub fn expandPattern(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError![]u8 {
    var buf: Buf = .{};
    defer buf.deinit(allocator);
    try expandParts(sh, allocator, w.parts, false, false, true, false, &buf, err_out);
    var chs: std.ArrayList(Ch) = .empty;
    defer chs.deinit(allocator);
    for (buf.pieces.items) |p| {
        switch (p) {
            .ch => |c| try chs.append(allocator, c),
            .@"break" => try chs.append(allocator, .{ .b = ' ', .quoted = true, .split = false }),
            .live => {},
        }
    }
    return try toPattern(allocator, chs.items);
}

pub fn expandRegex(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError![]u8 {
    var buf: Buf = .{};
    defer buf.deinit(allocator);
    try expandParts(sh, allocator, w.parts, false, false, false, false, &buf, err_out);

    var chs: std.ArrayList(Ch) = .empty;
    defer chs.deinit(allocator);
    for (buf.pieces.items) |p| {
        if (p == .ch) try chs.append(allocator, p.ch);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var mark_buf: [4]u8 = undefined;
    const mark_len = std.unicode.utf8Encode(@intCast(regex.literal_mark), &mark_buf) catch unreachable;
    const mark_bytes = mark_buf[0..mark_len];

    var in_bracket = false;
    var members: usize = 0;
    var i: usize = 0;
    while (i < chs.items.len) : (i += 1) {
        const ch = chs.items[i];
        if (in_bracket) {
            if (ch.quoted) {
                try out.appendSlice(allocator, mark_bytes);
                try out.append(allocator, ch.b);
                members += 1;
            } else if (ch.b == ']' and members > 0) {
                in_bracket = false;
                try out.append(allocator, ']');
            } else if (ch.b == '^' and members == 0 and out.items.len > 0 and out.items[out.items.len - 1] == '[') {
                try out.append(allocator, '^');
            } else if (ch.b == '[' and i + 1 < chs.items.len and !chs.items[i + 1].quoted and
                (chs.items[i + 1].b == ':' or chs.items[i + 1].b == '.' or chs.items[i + 1].b == '='))
            {
                const kind = chs.items[i + 1].b;
                try out.append(allocator, '[');
                try out.append(allocator, kind);
                i += 2;
                while (i < chs.items.len) : (i += 1) {
                    try out.append(allocator, chs.items[i].b);
                    if (chs.items[i].b == ']' and out.items.len > 3 and out.items[out.items.len - 2] == kind) break;
                }
                members += 1;
            } else {
                try out.append(allocator, ch.b);
                members += 1;
            }
        } else if (ch.quoted) {
            if (std.mem.indexOfScalar(u8, ".[]()*+?{}|^$\\", ch.b) != null) {
                try out.append(allocator, '\\');
            }
            try out.append(allocator, ch.b);
        } else {
            if (ch.b == '[') {
                in_bracket = true;
                members = 0;
            }
            try out.append(allocator, ch.b);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn expandTildePrefix(sh: *const Shell, allocator: std.mem.Allocator, s: []const u8, is_last_part: bool, stop_at_colon: bool) !?struct { home: []u8, end: usize } {
    if (s.len == 0 or s[0] != '~') return null;
    var end: usize = 1;
    while (end < s.len) : (end += 1) {
        if (s[end] == '/' or (stop_at_colon and s[end] == ':')) break;
    }
    const whole_prefix = end < s.len or is_last_part;
    if (!whole_prefix) return null;
    const user = s[1..end];
    const home: ?[]u8 = if (user.len == 0)
        try sh.getVarAlloc(allocator, "HOME")
    else if (std.mem.eql(u8, user, "+"))
        try sh.getVarAlloc(allocator, "PWD")
    else if (std.mem.eql(u8, user, "-"))
        try sh.getVarAlloc(allocator, "OLDPWD")
    else
        sys.homeOf(allocator, user);
    if (home) |h| return .{ .home = h, .end = end };
    return null;
}

fn expandParts(
    sh: *Shell,
    allocator: std.mem.Allocator,
    parts: []const ast.WordPart,
    quoted: bool,
    split_literals: bool,
    tilde: bool,
    tilde_after_colon: bool,
    buf: *Buf,
    err_out: *?[]u8,
) ExpandError!void {
    var at_colon = false;
    for (parts, 0..) |part, i| {
        const is_last = i + 1 == parts.len;
        switch (part) {
            .literal => |lit_raw| {
                var s = lit_raw;
                if (tilde and !quoted and (i == 0 or (tilde_after_colon and at_colon))) {
                    if (try expandTildePrefix(sh, allocator, s, is_last, tilde_after_colon)) |tp| {
                        defer allocator.free(tp.home);
                        try buf.pushBytes(allocator, tp.home, true, false);
                        s = s[tp.end..];
                    }
                }
                if (tilde and tilde_after_colon and !quoted and std.mem.indexOfScalar(u8, s, ':') != null) {
                    while (std.mem.indexOfScalar(u8, s, ':')) |pos| {
                        try buf.pushBytes(allocator, s[0 .. pos + 1], quoted, split_literals and !quoted);
                        s = s[pos + 1 ..];
                        if (try expandTildePrefix(sh, allocator, s, is_last, true)) |tp| {
                            defer allocator.free(tp.home);
                            try buf.pushBytes(allocator, tp.home, true, false);
                            s = s[tp.end..];
                        }
                    }
                }
                at_colon = !quoted and s.len > 0 and s[s.len - 1] == ':';
                try buf.pushBytes(allocator, s, quoted, split_literals and !quoted);
            },
            .quoted => |s| {
                at_colon = false;
                try buf.pieces.append(allocator, .live);
                try buf.pushBytes(allocator, s, true, false);
            },
            .double_quoted => |inner| {
                at_colon = false;
                var is_at_list = false;
                if (inner.len == 1 and inner[0] == .param) {
                    const prm = inner[0].param;
                    if (!prm.indirect) {
                        const op_ok = switch (prm.op) {
                            .plain, .keys, .substring, .trim_prefix, .trim_suffix, .replace, .case_conv, .transform => true,
                            else => false,
                        };
                        const is_at = std.mem.eql(u8, prm.name, "@") or
                            (if (prm.index) |idx| (if (idx.asLiteral()) |l| std.mem.eql(u8, l, "@") else false) else false);
                        is_at_list = op_ok and is_at;
                    }
                }
                if (!is_at_list) try buf.pieces.append(allocator, .live);
                try expandParts(sh, allocator, inner, true, false, false, false, buf, err_out);
            },
            .param => |prm| {
                at_colon = false;
                try expandParam(sh, allocator, prm, quoted, buf, err_out);
            },
            .command_subst => |prog| {
                at_colon = false;
                const out = try commandSubst(sh, allocator, prog);
                defer allocator.free(out);
                try buf.pushBytes(allocator, out, quoted, !quoted);
            },
            .proc_subst => |ps| {
                at_colon = false;
                const path = try bash.procSubst(sh, allocator, ps.output, ps.prog);
                defer allocator.free(path);
                try buf.pushBytes(allocator, path, true, false);
            },
            .arith => |w| {
                at_colon = false;
                const text = try expandString(sh, allocator, w, err_out);
                defer allocator.free(text);
                var aerr: ?[]u8 = null;
                const v = arith.eval(sh, text, &aerr) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    if (aerr) |m| {
                        defer sh.allocator.free(m);
                        err_out.* = try std.fmt.allocPrint(allocator, "arithmetic: {s}", .{m});
                    }
                    return error.ExpandFailed;
                };
                var num_buf: [32]u8 = undefined;
                const ns = std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable;
                try buf.pushBytes(allocator, ns, quoted, !quoted);
            },
        }
    }
}

fn ifsSep(sh: *const Shell) []const u8 {
    const ifs = sh.ifsSlice();
    if (ifs.len == 0) return "";
    const step = std.unicode.utf8ByteSequenceLength(ifs[0]) catch 1;
    const len = if (step <= ifs.len and (std.unicode.utf8Decode(ifs[0..step]) catch null) != null) step else 1;
    return ifs[0..len];
}

pub fn paramValue(sh: *const Shell, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    if (std.mem.eql(u8, name, "?")) return try std.fmt.allocPrint(allocator, "{d}", .{sh.status});
    if (std.mem.eql(u8, name, "$")) return try std.fmt.allocPrint(allocator, "{d}", .{sh.shell_pid});
    if (std.mem.eql(u8, name, "!")) return if (sh.last_bg) |p| try std.fmt.allocPrint(allocator, "{d}", .{p}) else null;
    if (std.mem.eql(u8, name, "#")) return try std.fmt.allocPrint(allocator, "{d}", .{sh.positional.items.len});
    if (std.mem.eql(u8, name, "-")) return try sh.opts.flagsAlloc(allocator);
    if (std.mem.eql(u8, name, "0")) return try allocator.dupe(u8, sh.arg0);
    if (std.mem.eql(u8, name, "@")) {
        if (sh.positional.items.len == 0) return null;
        return try joinSlices(allocator, sh.positional.items, " ");
    }
    if (std.mem.eql(u8, name, "*")) {
        if (sh.positional.items.len == 0) return null;
        return try joinSlices(allocator, sh.positional.items, ifsSep(sh));
    }
    if (std.mem.eql(u8, name, "RANDOM"))
        return try std.fmt.allocPrint(allocator, "{d}", .{sys.randomU32() & 0x7fff});
    if (std.mem.eql(u8, name, "SRANDOM"))
        return try std.fmt.allocPrint(allocator, "{d}", .{sys.randomU32()});
    if (std.mem.eql(u8, name, "SECONDS"))
        return try std.fmt.allocPrint(allocator, "{d}", .{@max(sys.realtimeSec() - sh.seconds_base, 0)});
    if (std.mem.eql(u8, name, "EPOCHSECONDS"))
        return try std.fmt.allocPrint(allocator, "{d}", .{sys.realtimeSec()});
    if (std.mem.eql(u8, name, "EPOCHREALTIME")) {
        const t = sys.realtimeMicros();
        const usec: u64 = @intCast(@max(t.usec, 0));
        return try std.fmt.allocPrint(allocator, "{d}.{d:0>6}", .{ t.sec, usec });
    }
    if (allDigits(name)) {
        const i = std.fmt.parseInt(usize, name, 10) catch return null;
        if (i == 0 or i > sh.positional.items.len) return null;
        return try allocator.dupe(u8, sh.positional.items[i - 1]);
    }
    return try sh.getVarAlloc(allocator, name);
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn subscriptKey(sh: *Shell, allocator: std.mem.Allocator, name: []const u8, idx: ast.Word, err_out: *?[]u8) ExpandError![]u8 {
    const text = try expandString(sh, allocator, idx, err_out);
    if (sh.isAssoc(name)) return text;
    defer allocator.free(text);
    var aerr: ?[]u8 = null;
    const v = arith.eval(sh, text, &aerr) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (aerr) |m| {
            defer sh.allocator.free(m);
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ name, m });
        }
        return error.ExpandFailed;
    };
    return try std.fmt.allocPrint(allocator, "{d}", .{v});
}

fn pushList(sh: *const Shell, allocator: std.mem.Allocator, items: []const []u8, star: bool, quoted: bool, buf: *Buf) !void {
    if (quoted and star) {
        const joined = try joinSlices(allocator, items, ifsSep(sh));
        defer allocator.free(joined);
        try buf.pushBytes(allocator, joined, true, false);
        return;
    }
    for (items, 0..) |item, i| {
        if (i > 0) try buf.pieces.append(allocator, .@"break");
        if (quoted) try buf.pieces.append(allocator, .live);
        try buf.pushBytes(allocator, item, quoted, !quoted);
    }
}

fn arithWord(sh: *Shell, allocator: std.mem.Allocator, w: ast.Word, err_out: *?[]u8) ExpandError!i64 {
    const t = try expandString(sh, allocator, w, err_out);
    defer allocator.free(t);
    var aerr: ?[]u8 = null;
    return arith.eval(sh, t, &aerr) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (aerr) |m| {
            defer sh.allocator.free(m);
            err_out.* = try std.fmt.allocPrint(allocator, "arithmetic: {s}", .{m});
        }
        return error.ExpandFailed;
    };
}

fn expandParam(sh: *Shell, allocator: std.mem.Allocator, p: *const ast.Param, quoted: bool, buf: *Buf, err_out: *?[]u8) ExpandError!void {
    // A `${...}` the parser did not understand is only an error when it is
    // actually expanded, like in dash and bash.
    switch (p.op) {
        .invalid => |raw| {
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: bad substitution", .{raw});
            return error.ExpandFailed;
        },
        else => {},
    }
    if (p.indirect) {
        const target = (try paramValue(sh, allocator, p.name)) orelse try allocator.dupe(u8, "");
        defer allocator.free(target);
        var name_slice: []const u8 = target;
        var idx_word: ?ast.Word = null;
        var idx_part: [1]ast.WordPart = undefined;
        if (std.mem.indexOfScalar(u8, target, '[')) |lb| {
            if (target[target.len - 1] == ']') {
                name_slice = target[0..lb];
                idx_part[0] = .{ .literal = target[lb + 1 .. target.len - 1] };
                idx_word = .{ .parts = &idx_part };
            }
        }
        const valid = ast.isName(name_slice) or allDigits(name_slice) or
            (name_slice.len == 1 and std.mem.indexOfScalar(u8, "@*#?-$!", name_slice[0]) != null);
        if (name_slice.len == 0 or !valid) {
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: invalid indirect expansion", .{p.name});
            return error.ExpandFailed;
        }
        const np: ast.Param = .{
            .name = name_slice,
            .op = p.op,
            .index = idx_word orelse p.index,
            .indirect = false,
        };
        return expandParam(sh, allocator, &np, quoted, buf, err_out);
    }

    const all_star: ?bool = if (p.index) |idx|
        if (idx.asLiteral()) |t|
            if (std.mem.eql(u8, t, "@")) false else if (std.mem.eql(u8, t, "*")) true else null
        else
            null
    else
        null;

    if (p.op == .keys) {
        const keys = try sh.arrayKeys(allocator, p.name);
        defer freeSlices(allocator, keys);
        try pushList(sh, allocator, keys, all_star == true, quoted, buf);
        return;
    }

    const is_pos_list = all_star == null and (std.mem.eql(u8, p.name, "@") or std.mem.eql(u8, p.name, "*"));
    if (all_star != null or is_pos_list) {
        const star = if (all_star) |s| s else std.mem.eql(u8, p.name, "*");
        const items: [][]u8 = if (all_star != null)
            try sh.arrayValues(allocator, p.name)
        else blk: {
            const copy = try allocator.alloc([]u8, sh.positional.items.len);
            var n: usize = 0;
            errdefer {
                for (copy[0..n]) |s| allocator.free(s);
                allocator.free(copy);
            }
            for (sh.positional.items, 0..) |s, i| {
                copy[i] = try allocator.dupe(u8, s);
                n += 1;
            }
            break :blk copy;
        };
        defer freeSlices(allocator, items);

        switch (p.op) {
            .plain => {
                try pushList(sh, allocator, items, star, quoted, buf);
                return;
            },
            .length => {
                var nbuf: [32]u8 = undefined;
                const ns = std.fmt.bufPrint(&nbuf, "{d}", .{items.len}) catch unreachable;
                try buf.pushBytes(allocator, ns, quoted, !quoted);
                return;
            },
            .substring => |sub| {
                const off = try arithWord(sh, allocator, sub.offset, err_out);
                const len: ?i64 = if (sub.length) |l| blk: {
                    const v = try arithWord(sh, allocator, l, err_out);
                    if (v < 0) {
                        err_out.* = try std.fmt.allocPrint(allocator, "{d}: substring expression < 0", .{v});
                        return error.ExpandFailed;
                    }
                    break :blk v;
                } else null;
                if (is_pos_list) {
                    var all = try allocator.alloc([]u8, items.len + 1);
                    defer allocator.free(all);
                    all[0] = sh.arg0;
                    @memcpy(all[1..], items);
                    const sr = bash.substringRange(all.len, off, len);
                    try pushList(sh, allocator, all[sr.start..sr.end], star, quoted, buf);
                } else if (try sh.arraySliceIndexed(allocator, p.name, off, len)) |sliced| {
                    defer freeSlices(allocator, sliced);
                    try pushList(sh, allocator, sliced, star, quoted, buf);
                } else {
                    const sr = bash.substringRange(items.len, off, len);
                    try pushList(sh, allocator, items[sr.start..sr.end], star, quoted, buf);
                }
                return;
            },
            .trim_prefix => |tp| {
                const pat = try expandPattern(sh, allocator, tp.pattern, err_out);
                defer allocator.free(pat);
                const mo = sh.opts.matchOpts(false);
                var mapped = try allocator.alloc([]u8, items.len);
                var n: usize = 0;
                defer {
                    for (mapped[0..n]) |s| allocator.free(s);
                    allocator.free(mapped);
                }
                for (items, 0..) |v, i| {
                    mapped[i] = try trimPrefix(allocator, v, pat, tp.longest, mo);
                    n += 1;
                }
                try pushList(sh, allocator, mapped, star, quoted, buf);
                return;
            },
            .trim_suffix => |ts| {
                const pat = try expandPattern(sh, allocator, ts.pattern, err_out);
                defer allocator.free(pat);
                const mo = sh.opts.matchOpts(false);
                var mapped = try allocator.alloc([]u8, items.len);
                var n: usize = 0;
                defer {
                    for (mapped[0..n]) |s| allocator.free(s);
                    allocator.free(mapped);
                }
                for (items, 0..) |v, i| {
                    mapped[i] = try trimSuffix(allocator, v, pat, ts.longest, mo);
                    n += 1;
                }
                try pushList(sh, allocator, mapped, star, quoted, buf);
                return;
            },
            .replace => |rep| {
                const pat = try expandPattern(sh, allocator, rep.pattern, err_out);
                defer allocator.free(pat);
                const with = try expandString(sh, allocator, rep.with, err_out);
                defer allocator.free(with);
                const mo = sh.opts.matchOpts(false);
                var mapped = try allocator.alloc([]u8, items.len);
                var n: usize = 0;
                defer {
                    for (mapped[0..n]) |s| allocator.free(s);
                    allocator.free(mapped);
                }
                for (items, 0..) |v, i| {
                    mapped[i] = try bash.replace(allocator, v, pat, with, rep.mode, mo);
                    n += 1;
                }
                try pushList(sh, allocator, mapped, star, quoted, buf);
                return;
            },
            .case_conv => |cc| {
                var mapped = try allocator.alloc([]u8, items.len);
                var n: usize = 0;
                defer {
                    for (mapped[0..n]) |s| allocator.free(s);
                    allocator.free(mapped);
                }
                for (items, 0..) |v, i| {
                    mapped[i] = try bash.changeCase(allocator, v, cc.upper, cc.all);
                    n += 1;
                }
                try pushList(sh, allocator, mapped, star, quoted, buf);
                return;
            },
            .transform => |op| {
                var mapped = try allocator.alloc([]u8, items.len);
                var n: usize = 0;
                defer {
                    for (mapped[0..n]) |s| allocator.free(s);
                    allocator.free(mapped);
                }
                for (items, 0..) |v, i| {
                    mapped[i] = try bash.transform(allocator, v, op);
                    n += 1;
                }
                try pushList(sh, allocator, mapped, star, quoted, buf);
                return;
            },
            else => {
                const sep = if (star) ifsSep(sh) else " ";
                const joined: ?[]u8 = if (items.len == 0) null else try joinSlices(allocator, items, sep);
                defer if (joined) |j| allocator.free(j);
                return expandScalar(sh, allocator, p, joined, quoted, buf, err_out);
            },
        }
    }

    const val: ?[]u8 = if (p.index) |idx| blk: {
        const key = try subscriptKey(sh, allocator, p.name, idx, err_out);
        defer allocator.free(key);
        break :blk try sh.arrayGetAlloc(allocator, p.name, key);
    } else try paramValue(sh, allocator, p.name);
    defer if (val) |v| allocator.free(v);

    return expandScalar(sh, allocator, p, val, quoted, buf, err_out);
}

fn requireParam(sh: *const Shell, allocator: std.mem.Allocator, name: []const u8, val: ?[]const u8, err_out: *?[]u8) ExpandError![]const u8 {
    if (val) |v| return v;
    if (sh.opts.nounset and !std.mem.eql(u8, name, "@") and !std.mem.eql(u8, name, "*")) {
        err_out.* = try std.fmt.allocPrint(allocator, "{s}: parameter not set", .{name});
        return error.ExpandFailed;
    }
    return "";
}

fn expandScalar(sh: *Shell, allocator: std.mem.Allocator, p: *const ast.Param, val: ?[]const u8, quoted: bool, buf: *Buf, err_out: *?[]u8) ExpandError!void {
    const isSet = struct {
        fn f(v: ?[]const u8, null_check: bool) bool {
            const s = v orelse return false;
            return !(null_check and s.len == 0);
        }
    }.f;

    var owned: ?[]u8 = null;
    defer if (owned) |o| allocator.free(o);

    const out_slice: []const u8 = switch (p.op) {
        .invalid => |raw| {
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: bad substitution", .{raw});
            return error.ExpandFailed;
        },
        .plain => try requireParam(sh, allocator, p.name, val, err_out),
        .length => blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            const n: usize = if (sh.isCLocale()) v.len else countChars(v);
            owned = try std.fmt.allocPrint(allocator, "{d}", .{n});
            break :blk owned.?;
        },
        .default => |d| blk: {
            if (isSet(val, d.null_check)) break :blk val orelse "";
            return expandParts(sh, allocator, d.word.parts, quoted, !quoted, true, false, buf, err_out);
        },
        .alternative => |d| {
            if (isSet(val, d.null_check)) {
                return expandParts(sh, allocator, d.word.parts, quoted, !quoted, true, false, buf, err_out);
            }
            return;
        },
        .assign => |d| blk: {
            if (isSet(val, d.null_check)) break :blk val orelse "";
            if (!ast.isName(p.name)) {
                err_out.* = try std.fmt.allocPrint(allocator, "{s}: cannot assign in this way", .{p.name});
                return error.ExpandFailed;
            }
            const v = try expandString(sh, allocator, d.word, err_out);
            owned = v;
            if (p.index) |idx| {
                const key = try subscriptKey(sh, allocator, p.name, idx, err_out);
                defer allocator.free(key);
                sh.setElement(p.name, key, v, false) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    if (sh.takeLastVarError()) |m| err_out.* = m;
                    return error.ExpandFailed;
                };
            } else {
                sh.setVar(p.name, v) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    if (sh.takeLastVarError()) |m| err_out.* = m;
                    return error.ExpandFailed;
                };
            }
            break :blk v;
        },
        .@"error" => |d| blk: {
            if (isSet(val, d.null_check)) break :blk val orelse "";
            const msg = try expandString(sh, allocator, d.word, err_out);
            defer allocator.free(msg);
            const m = if (msg.len == 0) "parameter null or not set" else msg;
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ p.name, m });
            return error.ExpandFailed;
        },
        .trim_prefix => |tp| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            const pat = try expandPattern(sh, allocator, tp.pattern, err_out);
            defer allocator.free(pat);
            owned = try trimPrefix(allocator, v, pat, tp.longest, sh.opts.matchOpts(false));
            break :blk owned.?;
        },
        .trim_suffix => |ts| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            const pat = try expandPattern(sh, allocator, ts.pattern, err_out);
            defer allocator.free(pat);
            owned = try trimSuffix(allocator, v, pat, ts.longest, sh.opts.matchOpts(false));
            break :blk owned.?;
        },
        .substring => |sub| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            const off = try arithWord(sh, allocator, sub.offset, err_out);
            const len: ?i64 = if (sub.length) |l| try arithWord(sh, allocator, l, err_out) else null;
            if (sh.isCLocale()) {
                const sr = bash.substringRange(v.len, off, len);
                break :blk v[sr.start..sr.end];
            } else {
                const b = try charBoundaries(allocator, v);
                defer allocator.free(b);
                const sr = bash.substringRange(b.len - 1, off, len);
                break :blk v[b[sr.start]..b[sr.end]];
            }
        },
        .replace => |rep| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            const pat = try expandPattern(sh, allocator, rep.pattern, err_out);
            defer allocator.free(pat);
            const with = try expandString(sh, allocator, rep.with, err_out);
            defer allocator.free(with);
            owned = try bash.replace(allocator, v, pat, with, rep.mode, sh.opts.matchOpts(false));
            break :blk owned.?;
        },
        .case_conv => |cc| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            owned = try bash.changeCase(allocator, v, cc.upper, cc.all);
            break :blk owned.?;
        },
        .transform => |op| blk: {
            const v = try requireParam(sh, allocator, p.name, val, err_out);
            if (val == null) break :blk "";
            owned = try bash.transform(allocator, v, op);
            break :blk owned.?;
        },
        .keys => "",
    };
    try buf.pushBytes(allocator, out_slice, quoted, !quoted);
}

// --- Command substitution & capture helpers ---

pub fn commandSubst(sh: *Shell, allocator: std.mem.Allocator, prog: ast.Program) ![]u8 {
    const p = sys.pipe() catch {
        sh.errPrint("cannot create pipe: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        return try allocator.dupe(u8, "");
    };
    const pid = sys.fork() catch {
        sh.errPrint("cannot fork: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        sys.close(p.r);
        sys.close(p.w);
        return try allocator.dupe(u8, "");
    };
    if (pid == 0) {
        sh.enterChild();
        sys.close(p.r);
        sys.dup2(p.w, 1) catch {};
        sys.close(p.w);
        _ = exec.runProgram(sh, prog);
        sh.exitChild();
    }
    sys.close(p.w);
    const out = try sys.readToEnd(allocator, p.r);
    sys.close(p.r);
    const st = sys.waitPid(pid);
    sh.cmdsub_status = st;
    var end = out.len;
    while (end > 0 and out[end - 1] == '\n') : (end -= 1) {}
    if (end == out.len) return out;
    const trimmed = try allocator.dupe(u8, out[0..end]);
    allocator.free(out);
    return trimmed;
}

pub const CaptureResult = struct { text: []u8, status: i32 };

pub fn captureStatus(sh: *Shell, allocator: std.mem.Allocator, src: []const u8) !CaptureResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var p = parser.Parser.init(allocator, arena.allocator(), src) catch
        return .{ .text = try allocator.dupe(u8, ""), .status = 1 };
    defer p.deinit();
    p.setFeatures(sh.opts.features());
    const prog = p.parseAll() catch
        return .{ .text = try allocator.dupe(u8, ""), .status = 1 };
    const saved_status = sh.status;
    const out = try commandSubst(sh, allocator, prog);
    const st = sh.cmdsub_status orelse saved_status;
    sh.status = saved_status;
    sh.cmdsub_status = null;
    return .{ .text = out, .status = st };
}

pub fn capture(sh: *Shell, allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const r = try captureStatus(sh, allocator, src);
    return r.text;
}

/// Expands prompt text after its backslash escapes are decoded: parameter
/// expansion and command substitution run as if the text were one quoted
/// word. On any parse or expansion error the text is returned unchanged.
pub fn expandPrompt(sh: *Shell, raw: []const u8) ![]u8 {
    const a = sh.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, ": \"");
    for (raw) |c| {
        switch (c) {
            '\\' => try src.appendSlice(a, "\\\\"),
            '"' => try src.appendSlice(a, "\\\""),
            '`' => try src.appendSlice(a, "\\`"),
            else => try src.append(a, c),
        }
    }
    try src.append(a, '"');

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var p = parser.Parser.init(a, arena.allocator(), src.items) catch return a.dupe(u8, raw);
    defer p.deinit();
    p.setFeatures(sh.opts.features());
    const prog = p.parseAll() catch return a.dupe(u8, raw);
    if (prog.items.len == 0) return a.dupe(u8, raw);
    const pipeline = prog.items[0].and_or.first;
    if (pipeline.commands.len == 0) return a.dupe(u8, raw);
    const word = switch (pipeline.commands[0]) {
        .simple => |sc| if (sc.words.len > 1) sc.words[1] else return a.dupe(u8, raw),
        else => return a.dupe(u8, raw),
    };
    const status = sh.status;
    var err_out: ?[]u8 = null;
    defer if (err_out) |m| a.free(m);
    const out = expandString(sh, a, word, &err_out) catch {
        sh.status = status;
        return a.dupe(u8, raw);
    };
    sh.status = status;
    return out;
}

pub fn spawnCapture(sh: *Shell, src: []const u8, key: []const u8, fd: i32, timeout_ms: u64) ?i32 {
    const pid = sys.fork() catch return null;
    if (pid == 0) {
        sh.enterChild();
        if (timeout_ms > 0) _ = alarm(@intCast(@divCeil(timeout_ms, 1000)));
        if (sys.openPath(sh.allocator, "/dev/null", .{ .ACCMODE = .RDWR })) |null_fd| {
            sys.dup2(null_fd, 0) catch {};
            sys.dup2(null_fd, 2) catch {};
            sys.close(null_fd);
        } else |_| {}
        const res = captureStatus(sh, sh.allocator, src) catch
            CaptureResult{ .text = "", .status = 1 };
        const raw: []const u8 = if (res.status == 0) res.text else "";
        var msg: std.ArrayList(u8) = .empty;
        msg.appendSlice(sh.allocator, key) catch {};
        msg.append(sh.allocator, 0x1f) catch {};
        for (raw) |b| {
            if (b != 0x1e and b != 0x1f and msg.items.len < 3000) {
                msg.append(sh.allocator, b) catch {};
            }
        }
        msg.append(sh.allocator, 0x1e) catch {};
        sys.writeAll(fd, msg.items) catch {};
        sys.exitNow(0);
    }
    return pid;
}

// --- Field splitting & pattern helpers ---

fn splitFields(sh: *const Shell, allocator: std.mem.Allocator, pieces: []const Piece) ![][]Ch {
    const ifs = sh.ifsSlice();
    const Delim = enum { none, ws, non_ws };

    var fields: std.ArrayList([]Ch) = .empty;
    errdefer {
        for (fields.items) |f| allocator.free(f);
        fields.deinit(allocator);
    }
    var cur: std.ArrayList(Ch) = .empty;
    defer cur.deinit(allocator);

    var live = false;
    var prev: Delim = .none;

    for (pieces) |p| {
        switch (p) {
            .live => live = true,
            .@"break" => {
                if (live) {
                    try fields.append(allocator, try cur.toOwnedSlice(allocator));
                }
                live = false;
                prev = .none;
            },
            .ch => |ch| {
                if (ch.split and std.mem.indexOfScalar(u8, ifs, ch.b) != null) {
                    const is_ws = ch.b == ' ' or ch.b == '\t' or ch.b == '\n';
                    if (is_ws) {
                        if (live) {
                            try fields.append(allocator, try cur.toOwnedSlice(allocator));
                            live = false;
                            prev = .ws;
                        }
                    } else if (live) {
                        try fields.append(allocator, try cur.toOwnedSlice(allocator));
                        live = false;
                        prev = .non_ws;
                    } else if (prev == .ws) {
                        prev = .non_ws;
                    } else {
                        try fields.append(allocator, try allocator.alloc(Ch, 0));
                        prev = .non_ws;
                    }
                } else {
                    try cur.append(allocator, ch);
                    live = true;
                    prev = .none;
                }
            },
        }
    }
    if (live) {
        try fields.append(allocator, try cur.toOwnedSlice(allocator));
    }
    return try fields.toOwnedSlice(allocator);
}

fn joinPieces(allocator: std.mem.Allocator, pieces: []const Piece, sep: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pieces) |p| {
        switch (p) {
            .ch => |c| try out.append(allocator, c.b),
            .@"break" => try out.appendSlice(allocator, sep),
            .live => {},
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn chsToBytes(allocator: std.mem.Allocator, chs: []const Ch) ![]u8 {
    const out = try allocator.alloc(u8, chs.len);
    for (chs, 0..) |c, i| out[i] = c.b;
    return out;
}

fn toPattern(allocator: std.mem.Allocator, chs: []const Ch) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (chs) |ch| {
        if (ch.quoted and std.mem.indexOfScalar(u8, "*?[]\\!^-+@()|", ch.b) != null) {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, ch.b);
    }
    return try out.toOwnedSlice(allocator);
}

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

fn countChars(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        n += 1;
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + step <= s.len and (std.unicode.utf8Decode(s[i .. i + step]) catch null) != null) step else 1;
    }
    return n;
}

fn trimPrefix(allocator: std.mem.Allocator, v: []const u8, pat: []const u8, longest: bool, mo: pattern.MatchOpts) ![]u8 {
    const b = try charBoundaries(allocator, v);
    defer allocator.free(b);
    if (longest) {
        var idx = b.len;
        while (idx > 0) {
            idx -= 1;
            const i = b[idx];
            if (pattern.matchesWith(allocator, pat, v[0..i], mo)) return try allocator.dupe(u8, v[i..]);
        }
    } else {
        for (b) |i| {
            if (pattern.matchesWith(allocator, pat, v[0..i], mo)) return try allocator.dupe(u8, v[i..]);
        }
    }
    return try allocator.dupe(u8, v);
}

fn trimSuffix(allocator: std.mem.Allocator, v: []const u8, pat: []const u8, longest: bool, mo: pattern.MatchOpts) ![]u8 {
    const b = try charBoundaries(allocator, v);
    defer allocator.free(b);
    if (longest) {
        for (b) |i| {
            if (pattern.matchesWith(allocator, pat, v[i..], mo)) return try allocator.dupe(u8, v[0..i]);
        }
    } else {
        var idx = b.len;
        while (idx > 0) {
            idx -= 1;
            const i = b[idx];
            if (pattern.matchesWith(allocator, pat, v[i..], mo)) return try allocator.dupe(u8, v[0..i]);
        }
    }
    return try allocator.dupe(u8, v);
}

fn joinSlices(allocator: std.mem.Allocator, items: []const []u8, sep: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (items, 0..) |s, i| {
        if (i > 0) try out.appendSlice(allocator, sep);
        try out.appendSlice(allocator, s);
    }
    return try out.toOwnedSlice(allocator);
}

fn freeSlices(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |s| allocator.free(s);
    allocator.free(items);
}
