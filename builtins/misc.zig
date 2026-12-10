//! Misc builtins: `type`, `command`, `times`.

const std = @import("std");
const sys = @import("../sys.zig");
const exec_mod = @import("../exec.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const Shell = shell_mod.Shell;

const keywords = [_][]const u8{
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!",
};

const help_topics = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "cd", .text = "cd [-L|-P] [dir] -- change the current directory" },
    .{ .name = "echo", .text = "echo [-n] [args...] -- write args to standard output" },
    .{ .name = "printf", .text = "printf [-v var] format [args...] -- formatted output" },
    .{ .name = "read", .text = "read [-r] [-p prompt] [-a array] [name...] -- read a line" },
    .{ .name = "set", .text = "set [-o option] [--] [args...] -- shell options and positional parameters" },
    .{ .name = "shopt", .text = "shopt [-s|-u] [name...] -- bash-style shell options" },
    .{ .name = "trap", .text = "trap [-l] [action] [signal...] -- set signal handlers" },
    .{ .name = "type", .text = "type [-a|-t|-p] name... -- describe how a name would be interpreted" },
    .{ .name = "history", .text = "history [-c] [n] -- show or clear command history" },
    .{ .name = "pushd", .text = "pushd [dir] -- push the current directory and change to dir" },
    .{ .name = "popd", .text = "popd -- return to the directory on top of the stack" },
    .{ .name = "dirs", .text = "dirs [-c] [-p] -- print the directory stack" },
    .{ .name = "wait", .text = "wait [-n] [id...] -- wait for background jobs" },
    .{ .name = "help", .text = "help [builtin...] -- show help for shell builtins" },
};

pub fn helpCmd(sh: *Shell, args: []const []const u8) i32 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    if (args.len <= 1) {
        out.appendSlice(sh.allocator, "flesh builtins:\n") catch return 1;
        for (help_topics) |t| {
            out.appendSlice(sh.allocator, "  ") catch return 1;
            out.appendSlice(sh.allocator, t.name) catch return 1;
            out.append(sh.allocator, '\n') catch return 1;
        }
        out.appendSlice(sh.allocator, "Use `help NAME` for details.\n") catch return 1;
        _ = sh.writeOut(out.items);
        return 0;
    }
    var st: i32 = 0;
    for (args[1..]) |name| {
        var found = false;
        for (help_topics) |t| {
            if (std.mem.eql(u8, t.name, name)) {
                out.appendSlice(sh.allocator, t.text) catch return 1;
                out.append(sh.allocator, '\n') catch return 1;
                found = true;
                break;
            }
        }
        if (!found) {
            if (sh.getBuiltin(name) != null) {
                out.appendSlice(sh.allocator, name) catch return 1;
                out.appendSlice(sh.allocator, ": shell builtin\n") catch return 1;
            } else {
                sh.errPrint("help: no help topics match `{s}'", .{name});
                st = 1;
            }
        }
    }
    _ = sh.writeOut(out.items);
    return st;
}

const Kind = union(enum) {
    alias: []u8,
    keyword,
    function,
    special,
    builtin,
    file: []u8,

    fn deinit(self: Kind, allocator: std.mem.Allocator) void {
        switch (self) {
            .alias => |s| allocator.free(s),
            .file => |s| allocator.free(s),
            else => {},
        }
    }
};

fn classify(sh: *const Shell, allocator: std.mem.Allocator, name: []const u8, skip_functions: bool) !?Kind {
    if (sh.aliases.get(name)) |v| {
        return .{ .alias = try allocator.dupe(u8, v) };
    }
    for (keywords) |kw| {
        if (std.mem.eql(u8, kw, name)) return .keyword;
    }
    if (sh.getBuiltin(name)) |b| {
        if (b.special) return .special;
    }
    if (!skip_functions and sh.functions.contains(name)) return .function;
    if (sh.getBuiltin(name) != null) return .builtin;
    if (try sh.findInPath(allocator, name)) |p| {
        if (std.mem.indexOfScalar(u8, name, '/') == null or sys.isExecutable(allocator, p)) {
            return .{ .file = p };
        }
        allocator.free(p);
    }
    return null;
}

fn describe(allocator: std.mem.Allocator, name: []const u8, k: Kind) ![]u8 {
    return switch (k) {
        .alias => |v| std.fmt.allocPrint(allocator, "{s} is an alias for {s}", .{ name, v }),
        .keyword => std.fmt.allocPrint(allocator, "{s} is a shell keyword", .{name}),
        .function => std.fmt.allocPrint(allocator, "{s} is a shell function", .{name}),
        .special => std.fmt.allocPrint(allocator, "{s} is a special shell builtin", .{name}),
        .builtin => std.fmt.allocPrint(allocator, "{s} is a shell builtin", .{name}),
        .file => |p| std.fmt.allocPrint(allocator, "{s} is {s}", .{ name, p }),
    };
}

pub fn typeCmd(sh: *Shell, args: []const []const u8) i32 {
    var word = false;
    var path_only = false;
    var force_path = false;
    var all = false;
    var no_func = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (a.len <= 1 or a[0] != '-') break;
        for (a[1..]) |c| {
            switch (c) {
                't' => word = true,
                'p' => path_only = true,
                'P' => force_path = true,
                'a' => all = true,
                'f' => no_func = true,
                else => {
                    sh.errPrint("type: -{c}: invalid option\ntype: usage: type [-afptP] name [name ...]", .{c});
                    return 2;
                },
            }
        }
    }

    var st: i32 = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);

    for (args[i..]) |name| {
        if (force_path) {
            if (findExecInPath(sh, name)) |p| {
                defer sh.allocator.free(p);
                out.appendSlice(sh.allocator, p) catch {};
                out.append(sh.allocator, '\n') catch {};
            } else {
                st = 1;
            }
            continue;
        }
        const k = (classify(sh, sh.allocator, name, no_func) catch null) orelse {
            if (!word and !path_only) sh.errPrint("type: {s}: not found", .{name});
            st = 1;
            continue;
        };
        defer k.deinit(sh.allocator);

        if (word) {
            const w: []const u8 = switch (k) {
                .alias => "alias",
                .keyword => "keyword",
                .function => "function",
                .special, .builtin => "builtin",
                .file => "file",
            };
            out.appendSlice(sh.allocator, w) catch {};
            out.append(sh.allocator, '\n') catch {};
        } else if (path_only) {
            if (k == .file) {
                out.appendSlice(sh.allocator, k.file) catch {};
                out.append(sh.allocator, '\n') catch {};
            }
        } else {
            const desc = describe(sh.allocator, name, k) catch continue;
            defer sh.allocator.free(desc);
            out.appendSlice(sh.allocator, desc) catch {};
            out.append(sh.allocator, '\n') catch {};
            if (all and k != .file) {
                if (findExecInPath(sh, name)) |p| {
                    defer sh.allocator.free(p);
                    const desc2 = std.fmt.allocPrint(sh.allocator, "{s} is {s}\n", .{ name, p }) catch continue;
                    defer sh.allocator.free(desc2);
                    out.appendSlice(sh.allocator, desc2) catch {};
                }
            }
        }
    }
    _ = sh.writeOut(out.items);
    return st;
}

fn findExecInPath(sh: *const Shell, name: []const u8) ?[]u8 {
    const p = (sh.findInPath(sh.allocator, name) catch null) orelse return null;
    if (sys.isExecutable(sh.allocator, p) and (std.mem.indexOfScalar(u8, name, '/') == null or sys.isFile(sh.allocator, p))) {
        return p;
    }
    sh.allocator.free(p);
    return null;
}

pub fn command(sh: *Shell, args: []const []const u8) i32 {
    var rest = args[1..];
    var mode: ?u8 = null;
    while (rest.len > 0) {
        const a = rest[0];
        if (std.mem.eql(u8, a, "-v")) {
            mode = 'v';
        } else if (std.mem.eql(u8, a, "-V")) {
            mode = 'V';
        } else if (std.mem.eql(u8, a, "-p")) {
            // accepted
        } else if (std.mem.eql(u8, a, "--")) {
            rest = rest[1..];
            break;
        } else break;
        rest = rest[1..];
    }
    if (rest.len == 0) return 0;

    if (mode) |m| {
        var st: i32 = 0;
        for (rest) |name| {
            const k = (classify(sh, sh.allocator, name, false) catch null) orelse {
                if (m == 'V') sh.errPrint("command: {s}: not found", .{name});
                st = 1;
                continue;
            };
            defer k.deinit(sh.allocator);
            const line = if (m == 'v') switch (k) {
                .file => |p| std.fmt.allocPrint(sh.allocator, "{s}\n", .{p}) catch continue,
                .alias => |v| blk: {
                    const q = vars_cmd.shellQuote(sh.allocator, v) catch continue;
                    defer sh.allocator.free(q);
                    break :blk std.fmt.allocPrint(sh.allocator, "alias {s}={s}\n", .{ name, q }) catch continue;
                },
                else => std.fmt.allocPrint(sh.allocator, "{s}\n", .{name}) catch continue,
            } else blk: {
                const desc = describe(sh.allocator, name, k) catch continue;
                defer sh.allocator.free(desc);
                break :blk std.fmt.allocPrint(sh.allocator, "{s}\n", .{desc}) catch continue;
            };
            defer sh.allocator.free(line);
            _ = sh.writeOut(line);
        }
        return st;
    }
    return exec_mod.runCommandNoFunctions(sh, rest);
}

pub fn times(sh: *Shell, _: []const []const u8) i32 {
    var me = std.mem.zeroes(std.c.rusage);
    var kids = std.mem.zeroes(std.c.rusage);
    _ = std.c.getrusage(std.c.rusage.SELF, &me);
    _ = std.c.getrusage(std.c.rusage.CHILDREN, &kids);
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    const line = std.fmt.allocPrint(sh.allocator, "{s} {s}\n{s} {s}\n", .{
        fmtTimeval(&b1, me.utime),
        fmtTimeval(&b2, me.stime),
        fmtTimeval(&b3, kids.utime),
        fmtTimeval(&b4, kids.stime),
    }) catch return 1;
    defer sh.allocator.free(line);
    _ = sh.writeOut(line);
    return 0;
}

fn fmtTimeval(buf: *[32]u8, tv: std.c.timeval) []const u8 {
    const secs: f64 = @as(f64, @floatFromInt(tv.sec)) + @as(f64, @floatFromInt(tv.usec)) / 1_000_000.0;
    const mins: u64 = @intFromFloat(@floor(secs / 60.0));
    const rem: f64 = secs - @as(f64, @floatFromInt(mins)) * 60.0;
    return std.fmt.bufPrint(buf, "{d}m{d:.3}s", .{ mins, rem }) catch "0m0.000s";
}

test "classify treats pathnames as commands only when executable" {
    var sh = try Shell.init(std.testing.allocator);
    defer sh.deinit();
    const a = std.testing.allocator;

    // A pathname containing a slash is a command only if it is executable,
    // just like `command -v` and `type` in dash >= 0.5.13. The differential
    // suite cannot cover this because dash 0.5.12 accepted non-executable
    // pathnames, so the expectation is pinned here instead.
    try std.testing.expect((try classify(&sh, a, "/etc/passwd", false)) == null);
    try std.testing.expect((try classify(&sh, a, "/tmp", false)) == null);

    const k = (try classify(&sh, a, "/bin/sh", false)) orelse return error.TestUnexpectedResult;
    defer k.deinit(a);
    switch (k) {
        .file => {},
        else => return error.TestUnexpectedResult,
    }
}
