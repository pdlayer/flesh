//! `test` and `[`.

const std = @import("std");
const sys = @import("../sys.zig");
const shell_mod = @import("../shell.zig");
const Shell = shell_mod.Shell;

pub fn bracket(sh: *Shell, args: []const []const u8) i32 {
    if (args.len < 2 or !std.mem.eql(u8, args[args.len - 1], "]")) {
        sh.errMsg("[: missing ]");
        return 2;
    }
    return run(sh, args[1 .. args.len - 1]);
}

pub fn testCmd(sh: *Shell, args: []const []const u8) i32 {
    return run(sh, args[1..]);
}

fn run(sh: *const Shell, args: []const []const u8) i32 {
    var err_msg: ?[]u8 = null;
    const res = eval(sh.allocator, args, &err_msg) catch {
        if (err_msg) |m| {
            defer sh.allocator.free(m);
            sh.errPrint("test: {s}", .{m});
        }
        return 2;
    };
    return @intFromBool(!res);
}

const TestError = error{ BadExpr, OutOfMemory };

fn eval(allocator: std.mem.Allocator, args: []const []const u8, err_out: *?[]u8) TestError!bool {
    switch (args.len) {
        0 => return false,
        1 => return args[0].len > 0,
        2 => {
            if (std.mem.eql(u8, args[0], "!")) return args[1].len == 0;
            return unary(allocator, args[0], args[1], err_out);
        },
        3 => {
            if (isBinary(args[1])) return binary(allocator, args[0], args[1], args[2], err_out);
            if (std.mem.eql(u8, args[0], "!")) return !(try eval(allocator, args[1..], err_out));
            if (std.mem.eql(u8, args[0], "(") and std.mem.eql(u8, args[2], ")")) return args[1].len > 0;
        },
        4 => {
            if (std.mem.eql(u8, args[0], "!")) return !(try eval(allocator, args[1..], err_out));
            if (std.mem.eql(u8, args[0], "(") and std.mem.eql(u8, args[3], ")")) return eval(allocator, args[1..3], err_out);
        },
        else => {},
    }
    var p: Expr = .{ .allocator = allocator, .args = args, .err_out = err_out };
    const v = try p.parseOr();
    if (p.pos != args.len) {
        err_out.* = try std.fmt.allocPrint(allocator, "{s}: unexpected argument", .{args[p.pos]});
        return error.BadExpr;
    }
    return v;
}

const Expr = struct {
    allocator: std.mem.Allocator,
    args: []const []const u8,
    pos: usize = 0,
    err_out: *?[]u8,

    fn next(self: *Expr) ?[]const u8 {
        if (self.pos >= self.args.len) return null;
        const a = self.args[self.pos];
        self.pos += 1;
        return a;
    }

    fn peek(self: *const Expr) ?[]const u8 {
        if (self.pos >= self.args.len) return null;
        return self.args[self.pos];
    }

    fn parseOr(self: *Expr) TestError!bool {
        var v = try self.parseAnd();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "-o")) break;
            self.pos += 1;
            const r = try self.parseAnd();
            v = v or r;
        }
        return v;
    }

    fn parseAnd(self: *Expr) TestError!bool {
        var v = try self.parseNot();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "-a")) break;
            self.pos += 1;
            const r = try self.parseNot();
            v = v and r;
        }
        return v;
    }

    fn parseNot(self: *Expr) TestError!bool {
        if (self.peek()) |tok| {
            if (std.mem.eql(u8, tok, "!")) {
                self.pos += 1;
                return !(try self.parseNot());
            }
        }
        return self.primary();
    }

    fn primary(self: *Expr) TestError!bool {
        const a = self.next() orelse {
            self.err_out.* = try self.allocator.dupe(u8, "argument expected");
            return error.BadExpr;
        };
        if (std.mem.eql(u8, a, "(")) {
            const v = try self.parseOr();
            const cl = self.next();
            if (cl == null or !std.mem.eql(u8, cl.?, ")")) {
                self.err_out.* = try self.allocator.dupe(u8, "missing ')'");
                return error.BadExpr;
            }
            return v;
        }
        if (self.peek()) |op| {
            if (isBinary(op)) {
                self.pos += 1;
                const b = self.next() orelse {
                    self.err_out.* = try std.fmt.allocPrint(self.allocator, "{s}: argument expected", .{op});
                    return error.BadExpr;
                };
                return binary(self.allocator, a, op, b, self.err_out);
            }
        }
        if (a.len == 2 and a[0] == '-' and self.peek() != null and isUnary(a)) {
            const b = self.next().?;
            return unary(self.allocator, a, b, self.err_out);
        }
        return a.len > 0;
    }
};

fn isUnary(op: []const u8) bool {
    const ops = [_][]const u8{
        "-b", "-c", "-d", "-e", "-f", "-g", "-h", "-L", "-n", "-p", "-r", "-S", "-s", "-t", "-u", "-w", "-x", "-z", "-k", "-G", "-O",
    };
    for (ops) |o| if (std.mem.eql(u8, op, o)) return true;
    return false;
}

fn isBinary(op: []const u8) bool {
    const ops = [_][]const u8{
        "=", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef", "<", ">",
    };
    for (ops) |o| if (std.mem.eql(u8, op, o)) return true;
    return false;
}

fn unary(allocator: std.mem.Allocator, op: []const u8, a: []const u8, err_out: *?[]u8) TestError!bool {
    if (std.mem.eql(u8, op, "-n")) return a.len > 0;
    if (std.mem.eql(u8, op, "-z")) return a.len == 0;
    if (std.mem.eql(u8, op, "-e")) return sys.statPath(allocator, a) != null;
    if (std.mem.eql(u8, op, "-f")) return sys.isFile(allocator, a);
    if (std.mem.eql(u8, op, "-d")) return sys.isDir(allocator, a);
    if (std.mem.eql(u8, op, "-b")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFBLK;
    }
    if (std.mem.eql(u8, op, "-c")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFCHR;
    }
    if (std.mem.eql(u8, op, "-p")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFIFO;
    }
    if (std.mem.eql(u8, op, "-S")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFSOCK;
    }
    if (std.mem.eql(u8, op, "-h") or std.mem.eql(u8, op, "-L")) {
        const st = sys.lstatPath(allocator, a) orelse return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFLNK;
    }
    if (std.mem.eql(u8, op, "-s")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return st.size > 0;
    }
    if (std.mem.eql(u8, op, "-g")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & 0o2000) != 0;
    }
    if (std.mem.eql(u8, op, "-u")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & 0o4000) != 0;
    }
    if (std.mem.eql(u8, op, "-k")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return (st.mode & 0o1000) != 0;
    }
    if (std.mem.eql(u8, op, "-O")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return st.uid == sys.geteuid();
    }
    if (std.mem.eql(u8, op, "-G")) {
        const st = sys.statPath(allocator, a) orelse return false;
        return st.gid == sys.getegid();
    }
    if (std.mem.eql(u8, op, "-r")) return sys.accessPath(allocator, a, 4);
    if (std.mem.eql(u8, op, "-w")) return sys.accessPath(allocator, a, 2);
    if (std.mem.eql(u8, op, "-x")) return sys.accessPath(allocator, a, 1);
    if (std.mem.eql(u8, op, "-t")) {
        const fd = std.fmt.parseInt(i32, a, 10) catch {
            err_out.* = try std.fmt.allocPrint(allocator, "{s}: bad number", .{a});
            return error.BadExpr;
        };
        return sys.isattyFd(fd);
    }
    err_out.* = try std.fmt.allocPrint(allocator, "{s}: unknown operator", .{op});
    return error.BadExpr;
}

fn parseIntArg(allocator: std.mem.Allocator, s: []const u8, err_out: *?[]u8) TestError!i64 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return std.fmt.parseInt(i64, trimmed, 10) catch {
        err_out.* = try std.fmt.allocPrint(allocator, "{s}: integer expected", .{s});
        return error.BadExpr;
    };
}

fn binary(allocator: std.mem.Allocator, a: []const u8, op: []const u8, b: []const u8, err_out: *?[]u8) TestError!bool {
    if (std.mem.eql(u8, op, "=")) return std.mem.eql(u8, a, b);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, a, b);
    if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, a, b) == .lt;
    if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, a, b) == .gt;
    if (std.mem.eql(u8, op, "-eq")) return (try parseIntArg(allocator, a, err_out)) == (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-ne")) return (try parseIntArg(allocator, a, err_out)) != (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-lt")) return (try parseIntArg(allocator, a, err_out)) < (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-le")) return (try parseIntArg(allocator, a, err_out)) <= (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-gt")) return (try parseIntArg(allocator, a, err_out)) > (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-ge")) return (try parseIntArg(allocator, a, err_out)) >= (try parseIntArg(allocator, b, err_out));
    if (std.mem.eql(u8, op, "-nt")) {
        const sa = sys.statPath(allocator, a);
        const sb = sys.statPath(allocator, b);
        if (sa == null) return false;
        if (sb == null) return true;
        if (sa.?.mtime.sec != sb.?.mtime.sec) return sa.?.mtime.sec > sb.?.mtime.sec;
        return sa.?.mtime.nsec > sb.?.mtime.nsec;
    }
    if (std.mem.eql(u8, op, "-ot")) {
        const sa = sys.statPath(allocator, a);
        const sb = sys.statPath(allocator, b);
        if (sb == null) return false;
        if (sa == null) return true;
        if (sa.?.mtime.sec != sb.?.mtime.sec) return sa.?.mtime.sec < sb.?.mtime.sec;
        return sa.?.mtime.nsec < sb.?.mtime.nsec;
    }
    if (std.mem.eql(u8, op, "-ef")) {
        const sa = sys.statPath(allocator, a) orelse return false;
        const sb = sys.statPath(allocator, b) orelse return false;
        return sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor and sa.ino == sb.ino;
    }
    err_out.* = try std.fmt.allocPrint(allocator, "{s}: unknown operator", .{op});
    return error.BadExpr;
}
