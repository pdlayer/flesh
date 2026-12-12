//! Shell pattern matching (`case`, `${x%pat}`, pathname expansion).
//! Patterns use `\` to escape literal characters (produced by the expander).

const std = @import("std");
const sys = @import("sys.zig");

pub const MatchOpts = struct {
    extglob: bool = false,
    nocase: bool = false,
};

pub const GlobOpts = struct {
    matching: MatchOpts = .{},
    dotglob: bool = false,
    globstar: bool = false,
};

const raw_byte_base: u32 = 0x110000;
const step_limit: u64 = 10_000_000;

fn decodeUnits(allocator: std.mem.Allocator, s: []const u8) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            try out.append(allocator, s[i]);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.append(allocator, raw_byte_base | s[i]);
            i += 1;
            continue;
        };
        if (i + len <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + len])) |cp| {
                try out.append(allocator, cp);
                i += len;
                continue;
            } else |_| {}
        }
        try out.append(allocator, raw_byte_base | s[i]);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

pub fn startsWithFold(s: []const u8, prefix: []const u8) bool {
    if (prefix.len > s.len) return false;
    for (s[0..prefix.len], prefix) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

pub fn hasWildcards(pat: []const u8) bool {
    return hasWildcardsWith(pat, false);
}

pub fn hasWildcardsWith(pat: []const u8, extglob: bool) bool {
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        switch (pat[i]) {
            '\\' => i += 1,
            '*', '?', '[' => return true,
            '+', '@', '!' => if (extglob and i + 1 < pat.len and pat[i + 1] == '(') return true,
            else => {},
        }
    }
    return false;
}

pub fn unescape(allocator: std.mem.Allocator, pat: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < pat.len) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            try out.append(allocator, pat[i + 1]);
            i += 2;
        } else {
            try out.append(allocator, pat[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn matches(allocator: std.mem.Allocator, pat: []const u8, s: []const u8) bool {
    return matchesWith(allocator, pat, s, .{});
}

pub fn matchesWith(allocator: std.mem.Allocator, pat: []const u8, s: []const u8, opts: MatchOpts) bool {
    const pu = decodeUnits(allocator, pat) catch return false;
    defer allocator.free(pu);
    const su = decodeUnits(allocator, s) catch return false;
    defer allocator.free(su);

    if (opts.nocase or (opts.extglob and hasExtGroup(pu))) {
        var steps: u64 = step_limit;
        return extMatch(allocator, pu, su, opts, &steps);
    }
    return matchFrom(pu, su);
}

fn hasExtGroup(p: []const u32) bool {
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\\') {
            i += 1;
            continue;
        }
        if ((p[i] == '?' or p[i] == '*' or p[i] == '+' or p[i] == '@' or p[i] == '!') and
            i + 1 < p.len and p[i + 1] == '(' and groupEndQuick(p, i + 1) != null)
        {
            return true;
        }
    }
    return false;
}

fn groupEndQuick(p: []const u32, open: usize) ?usize {
    var depth: usize = 0;
    var i = open + 1;
    while (i < p.len) : (i += 1) {
        switch (p[i]) {
            '\\' => i += 1,
            '[' => {
                if (bracketEnd(p, i)) |end| {
                    i = end - 1;
                }
            },
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return i;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

const AltSpan = struct { a: usize, b: usize };
const GroupResult = struct { close: usize, alts: []AltSpan };

fn groupEnd(allocator: std.mem.Allocator, p: []const u32, open: usize) ?GroupResult {
    var depth: usize = 0;
    var alts: std.ArrayList(AltSpan) = .empty;
    var start = open + 1;
    var i = open + 1;
    while (i < p.len) : (i += 1) {
        switch (p[i]) {
            '\\' => i += 1,
            '[' => {
                if (bracketEnd(p, i)) |end| {
                    i = end - 1;
                }
            },
            '(' => depth += 1,
            '|' => if (depth == 0) {
                alts.append(allocator, .{ .a = start, .b = i }) catch {
                    alts.deinit(allocator);
                    return null;
                };
                start = i + 1;
            },
            ')' => {
                if (depth == 0) {
                    alts.append(allocator, .{ .a = start, .b = i }) catch {
                        alts.deinit(allocator);
                        return null;
                    };
                    const owned = alts.toOwnedSlice(allocator) catch {
                        alts.deinit(allocator);
                        return null;
                    };
                    return .{ .close = i, .alts = owned };
                }
                depth -= 1;
            },
            else => {},
        }
    }
    alts.deinit(allocator);
    return null;
}

fn bracketEnd(p: []const u32, start: usize) ?usize {
    var i = start + 1;
    if (i < p.len and (p[i] == '!' or p[i] == '^')) i += 1;
    if (i < p.len and p[i] == ']') i += 1;
    while (i < p.len) : (i += 1) {
        switch (p[i]) {
            '\\' => i += 1,
            '[' => {
                if (i + 1 < p.len and p[i + 1] == ':') {
                    if (findColonClose(p, i + 2)) |end_idx| {
                        i = end_idx + 1;
                        continue;
                    }
                }
            },
            ']' => return i + 1,
            else => {},
        }
    }
    return null;
}

fn findColonClose(p: []const u32, start: usize) ?usize {
    var i = start;
    while (i + 1 < p.len) : (i += 1) {
        if (p[i] == ':' and p[i + 1] == ']') return i;
    }
    return null;
}

fn sameUnit(a: u32, b: u32, nocase: bool) bool {
    if (a == b) return true;
    if (nocase and a < 128 and b < 128) {
        return std.ascii.toLower(@intCast(a)) == std.ascii.toLower(@intCast(b));
    }
    return false;
}

fn altMatches(allocator: std.mem.Allocator, p: []const u32, alts: []const AltSpan, t: []const u32, o: MatchOpts, steps: *u64) bool {
    for (alts) |sp| {
        if (extMatch(allocator, p[sp.a..sp.b], t, o, steps)) return true;
    }
    return false;
}

fn matchReps(allocator: std.mem.Allocator, p: []const u32, alts: []const AltSpan, s: []const u32, rest: []const u32, o: MatchOpts, steps: *u64) bool {
    if (extMatch(allocator, rest, s, o, steps)) return true;
    for (1..s.len + 1) |k| {
        if (altMatches(allocator, p, alts, s[0..k], o, steps) and
            matchReps(allocator, p, alts, s[k..], rest, o, steps))
        {
            return true;
        }
    }
    return false;
}

fn extMatch(allocator: std.mem.Allocator, p: []const u32, s: []const u32, o: MatchOpts, steps: *u64) bool {
    if (steps.* == 0) return false;
    steps.* -= 1;
    if (p.len == 0) return s.len == 0;
    const c = p[0];
    if (o.extglob and (c == '?' or c == '*' or c == '+' or c == '@' or c == '!') and p.len > 1 and p[1] == '(') {
        if (groupEnd(allocator, p, 1)) |gr| {
            defer allocator.free(gr.alts);
            const rest = p[gr.close + 1 ..];
            switch (c) {
                '@' => {
                    for (0..s.len + 1) |k| {
                        if (altMatches(allocator, p, gr.alts, s[0..k], o, steps) and
                            extMatch(allocator, rest, s[k..], o, steps)) return true;
                    }
                    return false;
                },
                '?' => {
                    if (extMatch(allocator, rest, s, o, steps)) return true;
                    for (0..s.len + 1) |k| {
                        if (altMatches(allocator, p, gr.alts, s[0..k], o, steps) and
                            extMatch(allocator, rest, s[k..], o, steps)) return true;
                    }
                    return false;
                },
                '!' => {
                    for (0..s.len + 1) |k| {
                        if (!altMatches(allocator, p, gr.alts, s[0..k], o, steps) and
                            extMatch(allocator, rest, s[k..], o, steps)) return true;
                    }
                    return false;
                },
                '*' => return matchReps(allocator, p, gr.alts, s, rest, o, steps),
                '+' => {
                    for (0..s.len + 1) |k| {
                        if (altMatches(allocator, p, gr.alts, s[0..k], o, steps) and
                            matchReps(allocator, p, gr.alts, s[k..], rest, o, steps)) return true;
                    }
                    return false;
                },
                else => {},
            }
        }
    }
    switch (c) {
        '*' => {
            var i: usize = 1;
            while (i < p.len and p[i] == '*' and !(o.extglob and i + 1 < p.len and p[i + 1] == '(')) : (i += 1) {}
            for (0..s.len + 1) |k| {
                if (extMatch(allocator, p[i..], s[k..], o, steps)) return true;
            }
            return false;
        },
        '?' => return s.len > 0 and extMatch(allocator, p[1..], s[1..], o, steps),
        '[' => {
            if (s.len == 0) return false;
            if (matchBracket(p, 0, s[0], o.nocase)) |br| {
                return br.ok and extMatch(allocator, p[br.next..], s[1..], o, steps);
            }
            return s[0] == '[' and extMatch(allocator, p[1..], s[1..], o, steps);
        },
        '\\' => {
            if (p.len > 1) {
                return s.len > 0 and sameUnit(p[1], s[0], o.nocase) and extMatch(allocator, p[2..], s[1..], o, steps);
            }
            return s.len > 0 and sameUnit('\\', s[0], o.nocase) and extMatch(allocator, p[1..], s[1..], o, steps);
        },
        else => return s.len > 0 and sameUnit(c, s[0], o.nocase) and extMatch(allocator, p[1..], s[1..], o, steps),
    }
}

fn matchFrom(p: []const u32, s: []const u32) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < s.len) {
        if (pi < p.len) {
            switch (p[pi]) {
                '*' => {
                    star_pi = pi;
                    star_si = si;
                    pi += 1;
                    continue;
                },
                '?' => {
                    pi += 1;
                    si += 1;
                    continue;
                },
                '[' => {
                    if (matchBracket(p, pi, s[si], false)) |br| {
                        if (br.ok) {
                            pi = br.next;
                            si += 1;
                            continue;
                        }
                    } else if (s[si] == '[') {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
                '\\' => {
                    if (pi + 1 < p.len and p[pi + 1] == s[si]) {
                        pi += 2;
                        si += 1;
                        continue;
                    }
                },
                else => {
                    if (p[pi] == s[si]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
            }
        }
        if (star_pi) |sp| {
            star_si += 1;
            pi = sp + 1;
            si = star_si;
        } else return false;
    }
    while (pi < p.len and p[pi] == '*') : (pi += 1) {}
    return pi == p.len;
}

const BracketMatch = struct { ok: bool, next: usize };

fn matchBracket(p: []const u32, start: usize, c: u32, nocase: bool) ?BracketMatch {
    var i = start + 1;
    const negate = i < p.len and (p[i] == '!' or p[i] == '^');
    if (negate) i += 1;

    var matched = false;
    var first = true;
    while (true) {
        if (i >= p.len) return null;
        const ch = p[i];
        if (ch == ']' and !first) {
            i += 1;
            break;
        }
        first = false;
        if (ch == '[' and i + 1 < p.len and p[i + 1] == ':') {
            if (findColonClose(p, i + 2)) |end_idx| {
                var name_buf: [32]u8 = undefined;
                const nlen = end_idx - (i + 2);
                if (nlen <= name_buf.len) {
                    var ok = true;
                    for (p[i + 2 .. end_idx], 0..) |u, k| {
                        if (u >= 128) {
                            ok = false;
                            break;
                        }
                        name_buf[k] = @intCast(u);
                    }
                    if (ok) {
                        const cls = name_buf[0..nlen];
                        if (testClassNocase(cls, c, nocase)) matched = true;
                        i = end_idx + 2;
                        continue;
                    }
                }
            }
        }
        const lo: u32 = if (ch == '\\' and i + 1 < p.len) p[i + 1] else ch;
        const after: usize = if (ch == '\\' and i + 1 < p.len) i + 2 else i + 1;
        if (after + 1 < p.len and p[after] == '-' and p[after + 1] != ']') {
            const hi: u32 = if (p[after + 1] == '\\' and after + 2 < p.len) p[after + 2] else p[after + 1];
            const next: usize = if (p[after + 1] == '\\' and after + 2 < p.len) after + 3 else after + 2;
            if (testRangeNocase(lo, hi, c, nocase)) matched = true;
            i = next;
        } else {
            if (sameUnit(lo, c, nocase)) matched = true;
            i = after;
        }
    }
    return .{ .ok = matched != negate, .next = i };
}

fn testRangeNocase(lo: u32, hi: u32, c: u32, nocase: bool) bool {
    if (lo <= c and c <= hi) return true;
    if (nocase and c < 128) {
        const b: u8 = @intCast(c);
        const l: u32 = std.ascii.toLower(b);
        const u: u32 = std.ascii.toUpper(b);
        if ((lo <= l and l <= hi) or (lo <= u and u <= hi)) return true;
    }
    return false;
}

fn testClassNocase(cls: []const u8, c: u32, nocase: bool) bool {
    if (classMatches(cls, c)) return true;
    if (nocase and c < 128) {
        const b: u8 = @intCast(c);
        const l: u32 = std.ascii.toLower(b);
        const u: u32 = std.ascii.toUpper(b);
        if (classMatches(cls, l) or classMatches(cls, u)) return true;
    }
    return false;
}

fn classMatches(class: []const u8, c: u32) bool {
    if (c >= 128) return false;
    const b: u8 = @intCast(c);
    if (std.mem.eql(u8, class, "alpha")) return std.ascii.isAlphabetic(b);
    if (std.mem.eql(u8, class, "digit")) return std.ascii.isDigit(b);
    if (std.mem.eql(u8, class, "alnum")) return std.ascii.isAlphanumeric(b);
    if (std.mem.eql(u8, class, "upper")) return std.ascii.isUpper(b);
    if (std.mem.eql(u8, class, "lower")) return std.ascii.isLower(b);
    if (std.mem.eql(u8, class, "space")) return std.ascii.isWhitespace(b);
    if (std.mem.eql(u8, class, "blank")) return b == ' ' or b == '\t';
    if (std.mem.eql(u8, class, "punct")) return std.ascii.isAscii(b) and !std.ascii.isAlphanumeric(b) and !std.ascii.isControl(b) and b != ' ';
    if (std.mem.eql(u8, class, "print")) return !std.ascii.isControl(b);
    if (std.mem.eql(u8, class, "graph")) return !std.ascii.isControl(b) and !std.ascii.isWhitespace(b);
    if (std.mem.eql(u8, class, "cntrl")) return std.ascii.isControl(b);
    if (std.mem.eql(u8, class, "xdigit")) return std.ascii.isHex(b);
    return false;
}

// --- Pathname expansion (glob) ---

const DirEntry = struct {
    name: []u8,
    is_dir: bool,
};

fn readDirEntries(allocator: std.mem.Allocator, dir_path: []const u8) ![]DirEntry {
    const z = try sys.cstr(allocator, if (dir_path.len == 0) "." else dir_path);
    defer allocator.free(z);
    const dir = std.c.opendir(z.ptr) orelse return try allocator.alloc(DirEntry, 0);
    defer _ = std.c.closedir(dir);

    var list: std.ArrayList(DirEntry) = .empty;
    errdefer {
        for (list.items) |e| allocator.free(e.name);
        list.deinit(allocator);
    }
    while (std.c.readdir(dir)) |ent| {
        const name_z: [*:0]const u8 = @ptrCast(&ent.name);
        const name = std.mem.span(name_z);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var is_dir_entry = ent.type == std.c.DT.DIR;
        if (ent.type == std.c.DT.UNKNOWN) {
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ if (dir_path.len == 0) "." else dir_path, name });
            defer allocator.free(full);
            if (sys.lstatPath(allocator, full)) |st| {
                is_dir_entry = (st.mode & std.c.S.IFMT) == std.c.S.IFDIR;
            }
        }
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .is_dir = is_dir_entry,
        });
    }
    std.mem.sort(DirEntry, list.items, {}, struct {
        fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return try list.toOwnedSlice(allocator);
}

fn walk(allocator: std.mem.Allocator, dir: []const u8, dotglob: bool, dirs_only: bool, out: *std.ArrayList([]u8)) !void {
    const entries = try readDirEntries(allocator, dir);
    defer {
        for (entries) |e| allocator.free(e.name);
        allocator.free(entries);
    }
    for (entries) |e| {
        if (!dotglob and e.name.len > 0 and e.name[0] == '.') continue;
        const full = try std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, e.name });
        if (e.is_dir) {
            const with_slash = try std.fmt.allocPrint(allocator, "{s}/", .{full});
            allocator.free(full);
            try out.append(allocator, with_slash);
            try walk(allocator, with_slash, dotglob, dirs_only, out);
        } else if (!dirs_only) {
            try out.append(allocator, full);
        } else {
            allocator.free(full);
        }
    }
}

pub fn glob(allocator: std.mem.Allocator, pat: []const u8) ![][]u8 {
    return globWith(allocator, pat, .{});
}

pub fn globWith(allocator: std.mem.Allocator, pat: []const u8, opts: GlobOpts) ![][]u8 {
    const extglob = opts.matching.extglob;
    const dirs_wanted = pat.len > 0 and pat[pat.len - 1] == '/';
    const absolute = pat.len > 0 and pat[0] == '/';

    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(allocator);
    var sit = std.mem.splitScalar(u8, pat, '/');
    while (sit.next()) |c| {
        if (c.len > 0) try comps.append(allocator, c);
    }

    var keep_slash: std.ArrayList([]u8) = .empty;
    defer {
        for (keep_slash.items) |k| allocator.free(k);
        keep_slash.deinit(allocator);
    }

    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |r| allocator.free(r);
        results.deinit(allocator);
    }
    try results.append(allocator, try allocator.dupe(u8, if (absolute) "/" else ""));

    for (comps.items, 0..) |comp, idx| {
        const last = idx == comps.items.len - 1;
        var next: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next.items) |r| allocator.free(r);
            next.deinit(allocator);
        }

        if (opts.globstar and std.mem.eql(u8, comp, "**")) {
            for (results.items) |base| {
                var found: std.ArrayList([]u8) = .empty;
                errdefer {
                    for (found.items) |f| allocator.free(f);
                    found.deinit(allocator);
                }
                try walk(allocator, base, opts.dotglob, !last or dirs_wanted, &found);
                if (last) {
                    if (base.len > 0 and !dirs_wanted) {
                        try keep_slash.append(allocator, try allocator.dupe(u8, base));
                        try next.append(allocator, try allocator.dupe(u8, base));
                    }
                    try next.appendSlice(allocator, found.items);
                    found.deinit(allocator);
                } else {
                    try next.append(allocator, try allocator.dupe(u8, base));
                    try next.appendSlice(allocator, found.items);
                    found.deinit(allocator);
                }
            }
            // Deduplicate consecutive identical entries.
            var wi: usize = 0;
            for (next.items) |item| {
                if (wi > 0 and std.mem.eql(u8, next.items[wi - 1], item)) {
                    allocator.free(item);
                } else {
                    next.items[wi] = item;
                    wi += 1;
                }
            }
            next.shrinkRetainingCapacity(wi);
        } else {
            for (results.items) |base| {
                if (!hasWildcardsWith(comp, extglob)) {
                    const unesc = try unescape(allocator, comp);
                    defer allocator.free(unesc);
                    const path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, unesc });
                    if (last) {
                        const ok = if (dirs_wanted) sys.isDir(allocator, path) else sys.lstatPath(allocator, path) != null;
                        if (ok) {
                            try next.append(allocator, path);
                        } else {
                            allocator.free(path);
                        }
                    } else if (sys.isDir(allocator, path)) {
                        const with_slash = try std.fmt.allocPrint(allocator, "{s}/", .{path});
                        allocator.free(path);
                        try next.append(allocator, with_slash);
                    } else {
                        allocator.free(path);
                    }
                    continue;
                }

                const entries = try readDirEntries(allocator, base);
                defer {
                    for (entries) |e| allocator.free(e.name);
                    allocator.free(entries);
                }
                const want_hidden = (comp.len > 0 and comp[0] == '.') or std.mem.startsWith(u8, comp, "\\.");
                for (entries) |e| {
                    if (!want_hidden and !opts.dotglob and e.name.len > 0 and e.name[0] == '.') continue;
                    if (!matchesWith(allocator, comp, e.name, opts.matching)) continue;
                    const path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, e.name });
                    if (last and !dirs_wanted) {
                        try next.append(allocator, path);
                    } else if (sys.isDir(allocator, path)) {
                        const with_slash = try std.fmt.allocPrint(allocator, "{s}/", .{path});
                        allocator.free(path);
                        try next.append(allocator, with_slash);
                    } else {
                        allocator.free(path);
                    }
                }
            }
        }

        for (results.items) |r| allocator.free(r);
        results.deinit(allocator);
        results = next;
        if (results.items.len == 0) return try results.toOwnedSlice(allocator);
    }

    if (!dirs_wanted) {
        for (results.items) |*r| {
            if (r.*.len > 1 and r.*[r.*.len - 1] == '/') {
                var keep = false;
                for (keep_slash.items) |ks| {
                    if (std.mem.eql(u8, ks, r.*)) {
                        keep = true;
                        break;
                    }
                }
                if (!keep) {
                    const trimmed = try allocator.dupe(u8, r.*[0 .. r.*.len - 1]);
                    allocator.free(r.*);
                    r.* = trimmed;
                }
            }
        }
    }

    std.mem.sort([]u8, results.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return try results.toOwnedSlice(allocator);
}

test "wildcards" {
    const a = std.testing.allocator;
    try std.testing.expect(matches(a, "*.rs", "main.rs"));
    try std.testing.expect(!matches(a, "*.rs", "main.c"));
    try std.testing.expect(matches(a, "a?c", "abc"));
    try std.testing.expect(matches(a, "[a-c]x", "bx"));
    try std.testing.expect(!matches(a, "[!a-c]x", "bx"));
    try std.testing.expect(matches(a, "[[:digit:]]*", "1abc"));
    try std.testing.expect(matches(a, "\\*", "*"));
    try std.testing.expect(!matches(a, "\\*", "x"));
    try std.testing.expect(matches(a, "[", "["));
    try std.testing.expect(matches(a, "*a*b*", "xxaxxbxx"));
    try std.testing.expect(matches(a, "", ""));
    try std.testing.expect(matches(a, "[]]", "]"));
}

test "startsWithFold" {
    try std.testing.expect(startsWithFold("README.md", "rea"));
    try std.testing.expect(startsWithFold(".fleshrc", ".FLES"));
    try std.testing.expect(startsWithFold("ReadMe", "rEaD"));
    try std.testing.expect(!startsWithFold("README", "readx"));
    try std.testing.expect(!startsWithFold("ab", "abc"));
    try std.testing.expect(startsWithFold("abc", ""));
}
