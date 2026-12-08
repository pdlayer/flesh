//! A small POSIX extended regular expression engine for `[[ =~ ]]`.
//! Supports: . [] [^] [:class:] * + ? {n,m} | () ^ $ and \d \w \s shorthands.
//! Backtracking with leftmost-longest POSIX/bash match semantics.

const std = @import("std");

/// Marks the next character of a bracket expression as a plain member.
pub const literal_mark: u32 = 0xF8FF;

/// Raw non-UTF-8 byte marker (above Unicode max 0x10FFFF).
const raw_byte_base: u32 = 0x110000;

const Node = union(enum) {
    char: u32,
    any,
    class: struct { neg: bool, items: []Item },
    start,
    end,
    group: struct { inner: *const Node, idx: usize },
    alt: []Node,
    concat: []Node,
    repeat: struct { inner: *const Node, min: usize, max: ?usize },
};

const Item = union(enum) {
    one: u32,
    range: struct { lo: u32, hi: u32 },
    named: []const u8,
};

const CapSpan = struct { a: usize, b: usize };

/// Decodes bytes into a slice of `u32` (Unicode scalar values, or `raw_byte_base | byte`
/// for invalid UTF-8 bytes) so regex matching is lossless on arbitrary byte strings.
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

fn encodeUnits(allocator: std.mem.Allocator, units: []const u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4]u8 = undefined;
    for (units) |u| {
        if (u >= raw_byte_base) {
            try out.append(allocator, @truncate(u & 0xFF));
        } else {
            const len = std.unicode.utf8Encode(@intCast(u), &buf) catch continue;
            try out.appendSlice(allocator, buf[0..len]);
        }
    }
    return try out.toOwnedSlice(allocator);
}

const CompileError = error{ InvalidRegex, OutOfMemory };

const Compiler = struct {
    arena: std.mem.Allocator,
    c: []const u32,
    i: usize = 0,
    groups: usize = 0,

    fn alt(self: *Compiler) CompileError!Node {
        var alts: std.ArrayList(Node) = .empty;
        try alts.append(self.arena, try self.concat());
        while (self.i < self.c.len and self.c[self.i] == '|') {
            self.i += 1;
            try alts.append(self.arena, try self.concat());
        }
        if (alts.items.len == 1) return alts.items[0];
        return .{ .alt = try alts.toOwnedSlice(self.arena) };
    }

    fn concat(self: *Compiler) !Node {
        var items: std.ArrayList(Node) = .empty;
        while (self.i < self.c.len) {
            const ch = self.c[self.i];
            if (ch == '|' or ch == ')') break;
            const a = try self.atom();
            try items.append(self.arena, try self.quantified(a));
        }
        return .{ .concat = try items.toOwnedSlice(self.arena) };
    }

    fn quantified(self: *Compiler, initial: Node) !Node {
        var cur = initial;
        while (self.i < self.c.len) {
            var min: usize = 0;
            var max: ?usize = null;
            switch (self.c[self.i]) {
                '*' => {
                    min = 0;
                    max = null;
                },
                '+' => {
                    min = 1;
                    max = null;
                },
                '?' => {
                    min = 0;
                    max = 1;
                },
                '{' => {
                    const close = std.mem.indexOfScalarPos(u32, self.c, self.i, '}') orelse return error.InvalidRegex;
                    var body_buf: [64]u8 = undefined;
                    var blen: usize = 0;
                    for (self.c[self.i + 1 .. close]) |u| {
                        if (u >= 128 or blen >= body_buf.len) return error.InvalidRegex;
                        body_buf[blen] = @intCast(u);
                        blen += 1;
                    }
                    const body = body_buf[0..blen];
                    if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
                        const a_str = std.mem.trim(u8, body[0..comma], " \t");
                        const b_str = std.mem.trim(u8, body[comma + 1 ..], " \t");
                        min = std.fmt.parseInt(usize, a_str, 10) catch return error.InvalidRegex;
                        max = if (b_str.len == 0) null else (std.fmt.parseInt(usize, b_str, 10) catch return error.InvalidRegex);
                    } else {
                        const n = std.fmt.parseInt(usize, std.mem.trim(u8, body, " \t"), 10) catch return error.InvalidRegex;
                        min = n;
                        max = n;
                    }
                    self.i = close;
                },
                else => return cur,
            }
            self.i += 1;
            const inner = try self.arena.create(Node);
            inner.* = cur;
            cur = .{ .repeat = .{ .inner = inner, .min = min, .max = max } };
        }
        return cur;
    }

    fn atom(self: *Compiler) !Node {
        const ch = self.c[self.i];
        self.i += 1;
        return switch (ch) {
            '.' => .any,
            '^' => .start,
            '$' => .end,
            '(' => {
                self.groups += 1;
                const n = self.groups;
                const inner_val = try self.alt();
                if (self.i >= self.c.len or self.c[self.i] != ')') return error.InvalidRegex;
                self.i += 1;
                const inner = try self.arena.create(Node);
                inner.* = inner_val;
                return .{ .group = .{ .inner = inner, .idx = n } };
            },
            '[' => try self.bracket(),
            '\\' => {
                if (self.i >= self.c.len) return error.InvalidRegex;
                const e = self.c[self.i];
                self.i += 1;
                return switch (e) {
                    'd' => .{ .class = .{ .neg = false, .items = try self.arena.dupe(Item, &.{.{ .named = "digit" }}) } },
                    'D' => .{ .class = .{ .neg = true, .items = try self.arena.dupe(Item, &.{.{ .named = "digit" }}) } },
                    'w' => .{ .class = .{ .neg = false, .items = try self.arena.dupe(Item, &.{ .{ .named = "alnum" }, .{ .one = '_' } }) } },
                    'W' => .{ .class = .{ .neg = true, .items = try self.arena.dupe(Item, &.{ .{ .named = "alnum" }, .{ .one = '_' } }) } },
                    's' => .{ .class = .{ .neg = false, .items = try self.arena.dupe(Item, &.{.{ .named = "space" }}) } },
                    'S' => .{ .class = .{ .neg = true, .items = try self.arena.dupe(Item, &.{.{ .named = "space" }}) } },
                    'n' => .{ .char = '\n' },
                    't' => .{ .char = '\t' },
                    else => .{ .char = e },
                };
            },
            else => .{ .char = ch },
        };
    }

    fn bracket(self: *Compiler) !Node {
        const neg = self.i < self.c.len and self.c[self.i] == '^';
        if (neg) self.i += 1;
        var items: std.ArrayList(Item) = .empty;
        var first = true;
        while (true) {
            if (self.i >= self.c.len) return error.InvalidRegex;
            var ch = self.c[self.i];
            if (ch == ']' and !first) {
                self.i += 1;
                break;
            }
            first = false;
            if (ch == literal_mark) {
                self.i += 1;
                if (self.i >= self.c.len) return error.InvalidRegex;
                ch = self.c[self.i];
            } else if (ch == '[' and self.i + 1 < self.c.len and self.c[self.i + 1] == ':') {
                if (findColonClose(self.c, self.i + 2)) |end_idx| {
                    var name_buf: [32]u8 = undefined;
                    const nlen = end_idx - (self.i + 2);
                    if (nlen <= name_buf.len) {
                        var ok = true;
                        for (self.c[self.i + 2 .. end_idx], 0..) |u, k| {
                            if (u >= 128) {
                                ok = false;
                                break;
                            }
                            name_buf[k] = @intCast(u);
                        }
                        if (ok) {
                            try items.append(self.arena, .{ .named = try self.arena.dupe(u8, name_buf[0..nlen]) });
                            self.i = end_idx + 2;
                            continue;
                        }
                    }
                }
            }
            self.i += 1;
            if (self.i + 1 < self.c.len and self.c[self.i] == '-' and self.c[self.i + 1] != ']') {
                var hi: u32 = undefined;
                if (self.c[self.i + 1] == literal_mark and self.i + 2 < self.c.len) {
                    hi = self.c[self.i + 2];
                    self.i += 3;
                } else {
                    hi = self.c[self.i + 1];
                    self.i += 2;
                }
                try items.append(self.arena, .{ .range = .{ .lo = ch, .hi = hi } });
            } else {
                try items.append(self.arena, .{ .one = ch });
            }
        }
        return .{ .class = .{ .neg = neg, .items = try items.toOwnedSlice(self.arena) } };
    }
};

fn findColonClose(c: []const u32, start: usize) ?usize {
    var i = start;
    while (i + 1 < c.len) : (i += 1) {
        if (c[i] == ':' and c[i + 1] == ']') return i;
    }
    return null;
}

fn namedMatches(class: []const u8, c: u32) bool {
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
    if (std.mem.eql(u8, class, "xdigit")) return std.ascii.isHex(b);
    if (std.mem.eql(u8, class, "cntrl")) return std.ascii.isControl(b);
    if (std.mem.eql(u8, class, "print")) return !std.ascii.isControl(b);
    if (std.mem.eql(u8, class, "graph")) return !std.ascii.isControl(b) and !std.ascii.isWhitespace(b);
    return false;
}

fn eqUnit(a: u32, b: u32, nocase: bool) bool {
    if (a == b) return true;
    if (nocase and a < 128 and b < 128) {
        return std.ascii.toLower(@intCast(a)) == std.ascii.toLower(@intCast(b));
    }
    return false;
}

fn classItemMatches(it: Item, c: u32, nocase: bool) bool {
    const check = struct {
        fn f(item: Item, x: u32) bool {
            return switch (item) {
                .one => |a| a == x,
                .range => |r| r.lo <= x and x <= r.hi,
                .named => |n| namedMatches(n, x),
            };
        }
    }.f;
    if (check(it, c)) return true;
    if (nocase and c < 128) {
        const b: u8 = @intCast(c);
        const lo: u32 = std.ascii.toLower(b);
        const hi: u32 = std.ascii.toUpper(b);
        if (lo != c and check(it, lo)) return true;
        if (hi != c and check(it, hi)) return true;
    }
    return false;
}

const Cont = union(enum) {
    done: *DoneState,
    group_end: struct {
        idx: usize,
        start_pos: usize,
        next: *const Cont,
    },
    seq: struct {
        rest: []const Node,
        next: *const Cont,
    },
    rep: struct {
        node: *const Node,
        min: usize,
        max: ?usize,
        count: usize,
        prev_pos: usize,
        next: *const Cont,
    },
};

const DoneState = struct {
    text_len: usize,
    best_end: ?usize = null,
    best_caps: []?CapSpan,
    budget: u32 = 100_000,
};

pub const Regex = struct {
    arena: std.heap.ArenaAllocator,
    root: Node,
    groups: usize,

    pub fn compile(allocator: std.mem.Allocator, pattern: []const u8) !Regex {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        const units = try decodeUnits(allocator, pattern);
        defer allocator.free(units);

        var c: Compiler = .{ .arena = arena.allocator(), .c = units };
        const root = try c.alt();
        if (c.i != units.len) return error.InvalidRegex;
        return .{ .arena = arena, .root = root, .groups = c.groups };
    }

    pub fn deinit(self: *Regex) void {
        self.arena.deinit();
    }

    pub fn captures(self: *const Regex, allocator: std.mem.Allocator, text: []const u8) !?[]?[]u8 {
        return self.capturesNocase(allocator, text, false);
    }

    pub fn capturesNocase(self: *const Regex, allocator: std.mem.Allocator, text: []const u8, nocase: bool) !?[]?[]u8 {
        const s = try decodeUnits(allocator, text);
        defer allocator.free(s);

        const caps = try allocator.alloc(?CapSpan, self.groups + 1);
        defer allocator.free(caps);
        const best_caps = try allocator.alloc(?CapSpan, self.groups + 1);
        defer allocator.free(best_caps);

        for (0..s.len + 1) |start| {
            @memset(caps, null);
            @memset(best_caps, null);
            var done_state: DoneState = .{
                .text_len = s.len,
                .best_caps = best_caps,
            };
            const done_cont: Cont = .{ .done = &done_state };
            _ = self.matchNode(&self.root, s, start, nocase, caps, &done_cont);
            if (done_state.best_end) |end| {
                best_caps[0] = .{ .a = start, .b = end };
                var out = try allocator.alloc(?[]u8, self.groups + 1);
                var filled: usize = 0;
                errdefer {
                    for (out[0..filled]) |opt| {
                        if (opt) |buf| allocator.free(buf);
                    }
                    allocator.free(out);
                }
                for (best_caps, 0..) |opt, idx| {
                    out[idx] = if (opt) |sp| try encodeUnits(allocator, s[sp.a..sp.b]) else null;
                    filled += 1;
                }
                return out;
            }
        }
        return null;
    }

    fn applyCont(self: *const Regex, k: *const Cont, s: []const u32, pos: usize, nocase: bool, caps: []?CapSpan) bool {
        switch (k.*) {
            .done => |st| {
                if (st.best_end == null or pos > st.best_end.?) {
                    st.best_end = pos;
                    @memcpy(st.best_caps, caps);
                }
                if (st.budget > 0) st.budget -= 1;
                return pos == st.text_len or st.budget == 0;
            },
            .group_end => |g| {
                const before = caps[g.idx];
                caps[g.idx] = .{ .a = g.start_pos, .b = pos };
                if (self.applyCont(g.next, s, pos, nocase, caps)) return true;
                caps[g.idx] = before;
                return false;
            },
            .seq => |sq| return self.matchSeq(sq.rest, s, pos, nocase, caps, sq.next),
            .rep => |r| {
                if (pos > r.prev_pos or r.count < r.min) {
                    return self.matchRep(r.node, r.min, r.max, r.count + 1, s, pos, nocase, caps, r.next);
                }
                return false;
            },
        }
    }

    fn matchNode(self: *const Regex, n: *const Node, s: []const u32, i: usize, nocase: bool, caps: []?CapSpan, k: *const Cont) bool {
        return switch (n.*) {
            .char => |c| i < s.len and eqUnit(c, s[i], nocase) and self.applyCont(k, s, i + 1, nocase, caps),
            .any => i < s.len and self.applyCont(k, s, i + 1, nocase, caps),
            .class => |cl| blk: {
                if (i >= s.len) break :blk false;
                var hit = false;
                for (cl.items) |it| {
                    if (classItemMatches(it, s[i], nocase)) {
                        hit = true;
                        break;
                    }
                }
                break :blk (hit != cl.neg) and self.applyCont(k, s, i + 1, nocase, caps);
            },
            .start => i == 0 and self.applyCont(k, s, i, nocase, caps),
            .end => i == s.len and self.applyCont(k, s, i, nocase, caps),
            .group => |g| blk: {
                const saved = caps[g.idx];
                const next_k: Cont = .{ .group_end = .{ .idx = g.idx, .start_pos = i, .next = k } };
                const ok = self.matchNode(g.inner, s, i, nocase, caps, &next_k);
                if (!ok) caps[g.idx] = saved;
                break :blk ok;
            },
            .alt => |alts| blk: {
                for (alts) |*a| {
                    if (self.matchNode(a, s, i, nocase, caps, k)) break :blk true;
                }
                break :blk false;
            },
            .concat => |items| self.matchSeq(items, s, i, nocase, caps, k),
            .repeat => |r| self.matchRep(r.inner, r.min, r.max, 0, s, i, nocase, caps, k),
        };
    }

    fn matchSeq(self: *const Regex, items: []const Node, s: []const u32, i: usize, nocase: bool, caps: []?CapSpan, k: *const Cont) bool {
        if (items.len == 0) return self.applyCont(k, s, i, nocase, caps);
        const next_k: Cont = .{ .seq = .{ .rest = items[1..], .next = k } };
        return self.matchNode(&items[0], s, i, nocase, caps, &next_k);
    }

    fn matchRep(self: *const Regex, n: *const Node, min: usize, max: ?usize, count: usize, s: []const u32, i: usize, nocase: bool, caps: []?CapSpan, k: *const Cont) bool {
        if (max == null or count < max.?) {
            const next_k: Cont = .{ .rep = .{
                .node = n,
                .min = min,
                .max = max,
                .count = count,
                .prev_pos = i,
                .next = k,
            } };
            if (self.matchNode(n, s, i, nocase, caps, &next_k)) return true;
        }
        return count >= min and self.applyCont(k, s, i, nocase, caps);
    }
};

pub fn freeCaptures(allocator: std.mem.Allocator, caps: []?[]u8) void {
    for (caps) |opt| {
        if (opt) |s| allocator.free(s);
    }
    allocator.free(caps);
}

test "regex matches" {
    const a = std.testing.allocator;
    const cases_match = [_]struct { p: []const u8, t: []const u8, ok: bool }{
        .{ .p = "^a.c$", .t = "abc", .ok = true },
        .{ .p = "^a.c$", .t = "abcd", .ok = false },
        .{ .p = "^(foo|bar)+$", .t = "foobarfoo", .ok = true },
        .{ .p = "^x{2,3}$", .t = "xxxx", .ok = false },
        .{ .p = "^[[:alpha:]_][[:alnum:]_]*$", .t = "_ab1", .ok = true },
        .{ .p = "^[^a-c]$", .t = "d", .ok = true },
        .{ .p = "^\\d+\\.\\d+$", .t = "3.14", .ok = true },
        .{ .p = "(a*)*b", .t = "aaab", .ok = true },
    };
    for (cases_match) |c| {
        var re = try Regex.compile(a, c.p);
        defer re.deinit();
        const got = try re.captures(a, c.t);
        if (got) |g| freeCaptures(a, g);
        try std.testing.expectEqual(c.ok, got != null);
    }

    var re = try Regex.compile(a, "([0-9]+)-([a-z]+)");
    defer re.deinit();
    const g = (try re.captures(a, "id 42-ab!")).?;
    defer freeCaptures(a, g);
    try std.testing.expectEqual(@as(usize, 3), g.len);
    try std.testing.expectEqualStrings("42-ab", g[0].?);
    try std.testing.expectEqualStrings("42", g[1].?);
    try std.testing.expectEqualStrings("ab", g[2].?);
}
