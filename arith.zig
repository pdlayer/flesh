//! Arithmetic expansion: `$(( ... ))`, C-like integer expressions with
//! bash additions (`++`, `--`, `**`, `,`, `base#num`, array elements).

const std = @import("std");
const shell_mod = @import("shell.zig");
const Shell = shell_mod.Shell;

pub const ArithError = error{
    ArithFailed,
    OutOfMemory,
};

const Tok = union(enum) {
    num: i64,
    name: []const u8,
    op: []const u8,
};

const ops = [_][]const u8{
    "<<=", ">>=", "**", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=",
    "&=",  "^=",  "|=", "+",  "-",  "*",  "/",  "%",  "<",  ">",  "&",  "^",  "|",  "!",  "~",  "?",  ":",  "=",
    "(",   ")",   "[",  "]",  ",",
};

const max_arith_depth: usize = 32;

pub fn parseNumber(raw: []const u8) ?i64 {
    var t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    var neg = false;
    if (t[0] == '-') {
        neg = true;
        t = t[1..];
    } else if (t[0] == '+') {
        t = t[1..];
    }
    if (t.len == 0) return null;
    const v: i64 = if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X"))
        std.fmt.parseInt(i64, t[2..], 16) catch return null
    else if (std.mem.indexOfScalar(u8, t, '#')) |hash| blk: {
        const base = std.fmt.parseInt(u8, t[0..hash], 10) catch return null;
        if (base < 2 or base > 36) return null;
        break :blk std.fmt.parseInt(i64, t[hash + 1 ..], base) catch return null;
    } else if (t.len > 1 and t[0] == '0')
        std.fmt.parseInt(i64, t[1..], 8) catch return null
    else
        std.fmt.parseInt(i64, t, 10) catch return null;
    return if (neg) -%v else v;
}

fn tokenize(allocator: std.mem.Allocator, s: []const u8, err_out: *?[]u8) ArithError![]Tok {
    var out: std.ArrayList(Tok) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
        } else if (std.ascii.isDigit(ch)) {
            const start = i;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '#')) : (i += 1) {}
            const text = s[start..i];
            const num = parseNumber(text) orelse {
                err_out.* = try std.fmt.allocPrint(allocator, "{s}: bad number", .{text});
                return error.ArithFailed;
            };
            try out.append(allocator, .{ .num = num });
        } else if (ch == '_' or std.ascii.isAlphabetic(ch)) {
            const start = i;
            while (i < s.len and (s[i] == '_' or std.ascii.isAlphanumeric(s[i]))) : (i += 1) {}
            try out.append(allocator, .{ .name = s[start..i] });
        } else {
            var matched: ?[]const u8 = null;
            for (ops) |op| {
                if (std.mem.startsWith(u8, s[i..], op)) {
                    matched = op;
                    break;
                }
            }
            const op = matched orelse {
                err_out.* = try std.fmt.allocPrint(allocator, "unexpected '{c}'", .{ch});
                return error.ArithFailed;
            };
            i += op.len;
            try out.append(allocator, .{ .op = op });
        }
    }
    return try out.toOwnedSlice(allocator);
}

const Place = union(enum) {
    @"var": []const u8,
    elem: struct { name: []const u8, key: []u8 },

    fn deinit(self: Place, allocator: std.mem.Allocator) void {
        switch (self) {
            .elem => |e| allocator.free(e.key),
            .@"var" => {},
        }
    }
};

const Evaluator = struct {
    sh: *Shell,
    allocator: std.mem.Allocator,
    toks: []const Tok,
    pos: usize = 0,
    depth: usize = 0,
    err_msg: *?[]u8,

    fn fail(self: *Evaluator, comptime fmt: []const u8, args: anytype) ArithError {
        if (self.err_msg.* == null) {
            self.err_msg.* = try std.fmt.allocPrint(self.allocator, fmt, args);
        }
        return error.ArithFailed;
    }

    fn peek(self: *const Evaluator) ?Tok {
        if (self.pos >= self.toks.len) return null;
        return self.toks[self.pos];
    }

    fn peekOp(self: *const Evaluator) ?[]const u8 {
        const t = self.peek() orelse return null;
        return switch (t) {
            .op => |o| o,
            else => null,
        };
    }

    fn readPlace(self: *Evaluator, p: Place) ArithError!i64 {
        const raw: ?[]u8 = switch (p) {
            .@"var" => |n| try self.sh.getVarAlloc(self.allocator, n),
            .elem => |e| try self.sh.arrayGetAlloc(self.allocator, e.name, e.key),
        };
        const v = raw orelse {
            if (self.sh.opts.nounset) {
                const name = switch (p) {
                    .@"var" => |n| n,
                    .elem => |e| e.name,
                };
                return self.fail("{s}: unbound variable", .{name});
            }
            return 0;
        };
        defer self.allocator.free(v);

        if (std.mem.trim(u8, v, " \t\r\n").len == 0) return 0;
        if (parseNumber(v)) |n| return n;

        if (self.depth >= max_arith_depth) {
            return self.fail("{s}: expression recursion level exceeded", .{v});
        }
        var sub_err: ?[]u8 = null;
        const sub_toks = tokenize(self.allocator, v, &sub_err) catch {
            if (sub_err) |m| self.allocator.free(m);
            return self.fail("{s}: bad number", .{v});
        };
        defer self.allocator.free(sub_toks);
        if (sub_toks.len == 0) return self.fail("{s}: bad number", .{v});

        var sub: Evaluator = .{
            .sh = self.sh,
            .allocator = self.allocator,
            .toks = sub_toks,
            .depth = self.depth + 1,
            .err_msg = self.err_msg,
        };
        const n = try sub.comma(true);
        if (sub.pos < sub.toks.len) {
            return self.fail("{s}: syntax error in expression", .{v});
        }
        return n;
    }

    fn writePlace(self: *Evaluator, p: Place, v: i64) ArithError!void {
        var buf: [32]u8 = undefined;
        const val_str = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
        switch (p) {
            .@"var" => |n| self.sh.setVar(n, val_str) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                if (self.sh.takeLastVarError()) |m| {
                    self.err_msg.* = m;
                }
                return error.ArithFailed;
            },
            .elem => |e| self.sh.setElement(e.name, e.key, val_str, false) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (self.sh.takeLastVarError()) |m| {
                    self.err_msg.* = m;
                }
                return error.ArithFailed;
            },
        }
    }

    fn place(self: *Evaluator, live: bool) ArithError!?Place {
        const t = self.peek() orelse return null;
        const n = switch (t) {
            .name => |s| s,
            else => return null,
        };
        if (self.pos + 1 < self.toks.len) {
            const nxt = self.toks[self.pos + 1];
            if (nxt == .op and std.mem.eql(u8, nxt.op, "[")) {
                self.pos += 2;
                var key: []u8 = undefined;
                if (self.sh.isAssoc(n)) {
                    var k: std.ArrayList(u8) = .empty;
                    errdefer k.deinit(self.allocator);
                    while (self.peek()) |tk| {
                        if (tk == .op and std.mem.eql(u8, tk.op, "]")) break;
                        switch (tk) {
                            .num => |x| {
                                var nbuf: [32]u8 = undefined;
                                try k.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, "{d}", .{x}) catch unreachable);
                            },
                            .name => |s| try k.appendSlice(self.allocator, s),
                            .op => |o| try k.appendSlice(self.allocator, o),
                        }
                        self.pos += 1;
                    }
                    key = try k.toOwnedSlice(self.allocator);
                } else {
                    const iv = try self.comma(live);
                    key = try std.fmt.allocPrint(self.allocator, "{d}", .{iv});
                }
                errdefer self.allocator.free(key);
                if (self.peekOp() == null or !std.mem.eql(u8, self.peekOp().?, "]")) {
                    return self.fail("expected ']'", .{});
                }
                self.pos += 1;
                return .{ .elem = .{ .name = n, .key = key } };
            }
        }
        self.pos += 1;
        return .{ .@"var" = n };
    }

    fn comma(self: *Evaluator, live: bool) ArithError!i64 {
        var v = try self.assign(live);
        while (self.peekOp()) |op| {
            if (!std.mem.eql(u8, op, ",")) break;
            self.pos += 1;
            v = try self.assign(live);
        }
        return v;
    }

    fn assign(self: *Evaluator, live: bool) ArithError!i64 {
        const save = self.pos;
        if (try self.place(live)) |p| {
            defer p.deinit(self.allocator);
            if (self.peekOp()) |op| {
                if (op[op.len - 1] == '=' and
                    !std.mem.eql(u8, op, "==") and
                    !std.mem.eql(u8, op, "!=") and
                    !std.mem.eql(u8, op, "<=") and
                    !std.mem.eql(u8, op, ">="))
                {
                    self.pos += 1;
                    const rhs = try self.assign(live);
                    if (!live) return 0;
                    const v = if (std.mem.eql(u8, op, "="))
                        rhs
                    else
                        try self.binop(op[0 .. op.len - 1], try self.readPlace(p), rhs);
                    try self.writePlace(p, v);
                    return v;
                }
            }
        }
        self.pos = save;
        return self.ternary(live);
    }

    fn ternary(self: *Evaluator, live: bool) ArithError!i64 {
        const c = try self.binary(0, live);
        if (self.peekOp()) |op| {
            if (std.mem.eql(u8, op, "?")) {
                self.pos += 1;
                const a = try self.comma(live and c != 0);
                if (self.peekOp() == null or !std.mem.eql(u8, self.peekOp().?, ":")) {
                    return self.fail("expected ':'", .{});
                }
                self.pos += 1;
                const b = try self.assign(live and c == 0);
                return if (c != 0) a else b;
            }
        }
        return c;
    }

    fn inLevel(level: usize, op: []const u8) bool {
        return switch (level) {
            0 => std.mem.eql(u8, op, "||"),
            1 => std.mem.eql(u8, op, "&&"),
            2 => std.mem.eql(u8, op, "|"),
            3 => std.mem.eql(u8, op, "^"),
            4 => std.mem.eql(u8, op, "&"),
            5 => std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!="),
            6 => std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<=") or std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">="),
            7 => std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>"),
            8 => std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "-"),
            9 => std.mem.eql(u8, op, "*") or std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%"),
            else => false,
        };
    }

    fn binary(self: *Evaluator, level: usize, live: bool) ArithError!i64 {
        if (level == 10) return self.power(live);
        var lhs = try self.binary(level + 1, live);
        while (self.peekOp()) |op| {
            if (!inLevel(level, op)) break;
            self.pos += 1;
            const rhs_live = if (std.mem.eql(u8, op, "&&"))
                (live and lhs != 0)
            else if (std.mem.eql(u8, op, "||"))
                (live and lhs == 0)
            else
                live;
            const rhs = try self.binary(level + 1, rhs_live);
            if (std.mem.eql(u8, op, "&&")) {
                lhs = @intFromBool(lhs != 0 and rhs != 0);
            } else if (std.mem.eql(u8, op, "||")) {
                lhs = @intFromBool(lhs != 0 or rhs != 0);
            } else if (!live) {
                lhs = 0;
            } else {
                lhs = try self.binop(op, lhs, rhs);
            }
        }
        return lhs;
    }

    fn power(self: *Evaluator, live: bool) ArithError!i64 {
        const base = try self.unary(live);
        if (self.peekOp()) |op| {
            if (std.mem.eql(u8, op, "**")) {
                self.pos += 1;
                const exp = try self.power(live);
                if (!live) return 0;
                if (exp < 0) return self.fail("exponent less than 0", .{});
                return wrappingPow(base, @intCast(exp));
            }
        }
        return base;
    }

    fn unary(self: *Evaluator, live: bool) ArithError!i64 {
        if (self.peekOp()) |op| {
            if (std.mem.eql(u8, op, "++") or std.mem.eql(u8, op, "--")) {
                self.pos += 1;
                const p = (try self.place(live)) orelse return self.fail("++/-- needs a variable", .{});
                defer p.deinit(self.allocator);
                if (!live) return 0;
                const delta: i64 = if (std.mem.eql(u8, op, "++")) 1 else -1;
                const v = (try self.readPlace(p)) +% delta;
                try self.writePlace(p, v);
                return v;
            }
            if (std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "!") or std.mem.eql(u8, op, "~")) {
                self.pos += 1;
                const v = try self.unary(live);
                if (std.mem.eql(u8, op, "-")) return -%v;
                if (std.mem.eql(u8, op, "+")) return v;
                if (std.mem.eql(u8, op, "!")) return @intFromBool(v == 0);
                return ~v;
            }
        }
        return self.postfix(live);
    }

    fn postfix(self: *Evaluator, live: bool) ArithError!i64 {
        const save = self.pos;
        if (try self.place(live)) |p| {
            defer p.deinit(self.allocator);
            var inc_op: ?[]const u8 = null;
            if (self.peekOp()) |op| {
                if (std.mem.eql(u8, op, "++") or std.mem.eql(u8, op, "--")) {
                    self.pos += 1;
                    inc_op = op;
                }
            }
            if (!live) return 0;
            const v = try self.readPlace(p);
            if (inc_op) |op| {
                const delta: i64 = if (std.mem.eql(u8, op, "++")) 1 else -1;
                try self.writePlace(p, v +% delta);
            }
            return v;
        }
        self.pos = save;
        return self.primary(live);
    }

    fn primary(self: *Evaluator, live: bool) ArithError!i64 {
        const t = self.peek() orelse return self.fail("arithmetic syntax error", .{});
        switch (t) {
            .num => |n| {
                self.pos += 1;
                return n;
            },
            .op => |o| {
                if (std.mem.eql(u8, o, "(")) {
                    self.pos += 1;
                    const v = try self.comma(live);
                    if (self.peekOp() == null or !std.mem.eql(u8, self.peekOp().?, ")")) {
                        return self.fail("expected ')'", .{});
                    }
                    self.pos += 1;
                    return v;
                }
                return self.fail("arithmetic syntax error", .{});
            },
            else => return self.fail("arithmetic syntax error", .{}),
        }
    }

    fn binop(self: *Evaluator, op: []const u8, a: i64, b: i64) ArithError!i64 {
        if (std.mem.eql(u8, op, "+")) return a +% b;
        if (std.mem.eql(u8, op, "-")) return a -% b;
        if (std.mem.eql(u8, op, "*")) return a *% b;
        if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%")) {
            if (b == 0) return self.fail("division by zero", .{});
            if (a == std.math.minInt(i64) and b == -1) {
                return if (std.mem.eql(u8, op, "/")) std.math.minInt(i64) else 0;
            }
            return if (std.mem.eql(u8, op, "/")) @divTrunc(a, b) else @rem(a, b);
        }
        if (std.mem.eql(u8, op, "<<")) return a << @as(u6, @truncate(@as(u64, @bitCast(b))));
        if (std.mem.eql(u8, op, ">>")) return a >> @as(u6, @truncate(@as(u64, @bitCast(b))));
        if (std.mem.eql(u8, op, "<")) return @intFromBool(a < b);
        if (std.mem.eql(u8, op, "<=")) return @intFromBool(a <= b);
        if (std.mem.eql(u8, op, ">")) return @intFromBool(a > b);
        if (std.mem.eql(u8, op, ">=")) return @intFromBool(a >= b);
        if (std.mem.eql(u8, op, "==")) return @intFromBool(a == b);
        if (std.mem.eql(u8, op, "!=")) return @intFromBool(a != b);
        if (std.mem.eql(u8, op, "&")) return a & b;
        if (std.mem.eql(u8, op, "^")) return a ^ b;
        if (std.mem.eql(u8, op, "|")) return a | b;
        if (std.mem.eql(u8, op, "**")) return wrappingPow(a, if (b > 0) @intCast(b) else 0);
        return self.fail("unknown operator '{s}'", .{op});
    }
};

fn wrappingPow(base_in: i64, exp_in: u64) i64 {
    var result: i64 = 1;
    var base = base_in;
    var exp = exp_in;
    while (exp > 0) {
        if (exp & 1 != 0) result *%= base;
        base *%= base;
        exp >>= 1;
    }
    return result;
}

/// Evaluates an arithmetic expression. On `error.ArithFailed`, `err_out.*` holds
/// an allocated diagnostic message owned by `sh.allocator`.
pub fn eval(sh: *Shell, expr: []const u8, err_out: *?[]u8) ArithError!i64 {
    err_out.* = null;
    const toks = try tokenize(sh.allocator, expr, err_out);
    defer sh.allocator.free(toks);
    if (toks.len == 0) return 0;
    var e: Evaluator = .{
        .sh = sh,
        .allocator = sh.allocator,
        .toks = toks,
        .err_msg = err_out,
    };
    const v = try e.comma(true);
    if (e.pos != e.toks.len) {
        return e.fail("arithmetic syntax error", .{});
    }
    return v;
}
