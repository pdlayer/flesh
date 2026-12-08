//! Filesystem builtins: `cd`, `pwd`, `umask`.

const std = @import("std");
const sys = @import("../sys.zig");
const shell_mod = @import("../shell.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

fn normalizeChecked(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            const cur = try joinSlash(allocator, parts.items);
            defer allocator.free(cur);
            if (!sys.isDir(allocator, cur)) return null;
            if (parts.items.len > 0) _ = parts.pop();
        } else {
            try parts.append(allocator, c);
        }
    }
    return try joinSlash(allocator, parts.items);
}

fn joinSlash(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '/');
    for (parts, 0..) |p, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, p);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn cd(sh: *Shell, args: []const []const u8) i32 {
    var physical = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-P")) {
            physical = true;
        } else if (std.mem.eql(u8, a, "-L")) {
            physical = false;
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else break;
    }
    var print = false;
    const target_owned: []u8 = if (i >= args.len) blk: {
        const h = sh.getVarSlice("HOME") orelse return reg.usage(sh, "cd", "HOME not set");
        if (h.len == 0) return reg.usage(sh, "cd", "HOME not set");
        break :blk sh.allocator.dupe(u8, h) catch return 1;
    } else if (std.mem.eql(u8, args[i], "-")) blk: {
        print = true;
        const o = sh.getVarSlice("OLDPWD") orelse return reg.usage(sh, "cd", "OLDPWD not set");
        break :blk sh.allocator.dupe(u8, o) catch return 1;
    } else sh.allocator.dupe(u8, args[i]) catch return 1;
    defer sh.allocator.free(target_owned);

    const pwd_owned: []u8 = blk: {
        if (sh.getVarSlice("PWD")) |p| {
            if (p.len > 0) break :blk sh.allocator.dupe(u8, p) catch return 1;
        }
        break :blk sys.getcwdAlloc(sh.allocator) catch (sh.allocator.dupe(u8, "") catch return 1);
    };
    defer sh.allocator.free(pwd_owned);

    const Cand = struct { path: []u8, from_cdpath: bool };
    var candidates: std.ArrayList(Cand) = .empty;
    defer {
        for (candidates.items) |c| sh.allocator.free(c.path);
        candidates.deinit(sh.allocator);
    }

    const relative = target_owned.len > 0 and
        target_owned[0] != '/' and
        !std.mem.startsWith(u8, target_owned, "./") and
        !std.mem.startsWith(u8, target_owned, "../") and
        !std.mem.eql(u8, target_owned, ".") and
        !std.mem.eql(u8, target_owned, "..");

    if (relative) {
        if (sh.getVarSlice("CDPATH")) |cdpath| {
            if (cdpath.len > 0) {
                var it = std.mem.splitScalar(u8, cdpath, ':');
                while (it.next()) |d| {
                    if (d.len == 0) {
                        candidates.append(sh.allocator, .{
                            .path = sh.allocator.dupe(u8, target_owned) catch return 1,
                            .from_cdpath = false,
                        }) catch return 1;
                    } else {
                        candidates.append(sh.allocator, .{
                            .path = std.fmt.allocPrint(sh.allocator, "{s}/{s}", .{ d, target_owned }) catch return 1,
                            .from_cdpath = true,
                        }) catch return 1;
                    }
                }
            }
        }
    }
    candidates.append(sh.allocator, .{
        .path = sh.allocator.dupe(u8, target_owned) catch return 1,
        .from_cdpath = false,
    }) catch return 1;

    for (candidates.items) |cand| {
        const full = if (cand.path.len > 0 and cand.path[0] == '/')
            sh.allocator.dupe(u8, cand.path) catch return 1
        else
            std.fmt.allocPrint(sh.allocator, "{s}/{s}", .{ pwd_owned, cand.path }) catch return 1;
        defer sh.allocator.free(full);

        var logical: ?[]u8 = null;
        defer if (logical) |l| sh.allocator.free(l);
        if (!physical) {
            logical = (normalizeChecked(sh.allocator, full) catch null) orelse continue;
        }
        const dest = if (physical) cand.path else logical.?;
        if (sys.chdirPath(sh.allocator, dest)) |_| {
            const new_pwd: []u8 = if (physical)
                sys.getcwdAlloc(sh.allocator) catch (sh.allocator.dupe(u8, dest) catch return 1)
            else
                sh.allocator.dupe(u8, logical.?) catch return 1;
            defer sh.allocator.free(new_pwd);
            sh.setVar("OLDPWD", pwd_owned) catch {};
            sh.setVar("PWD", new_pwd) catch {};
            if (print or cand.from_cdpath) {
                const line = std.fmt.allocPrint(sh.allocator, "{s}\n", .{new_pwd}) catch return 0;
                defer sh.allocator.free(line);
                _ = sh.writeOut(line);
            }
            return 0;
        } else |_| {}
    }

    sys.chdirPath(sh.allocator, target_owned) catch {};
    sh.errPrint("cd: {s}: {s}", .{ target_owned, sys.strerrorSlice(sys.errnoCode()) });
    return 1;
}

pub fn pwd(sh: *Shell, args: []const []const u8) i32 {
    var physical = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (a.len <= 1 or a[0] != '-') break;
        for (a[1..]) |c| {
            switch (c) {
                'P' => physical = true,
                'L' => physical = false,
                else => {
                    sh.errPrint("pwd: -{c}: invalid option", .{c});
                    return 2;
                },
            }
        }
    }
    if (!physical) {
        if (sh.getVarSlice("PWD")) |p| {
            if (p.len > 0 and p[0] == '/') {
                const line = std.fmt.allocPrint(sh.allocator, "{s}\n", .{p}) catch return 1;
                defer sh.allocator.free(line);
                _ = sh.writeOut(line);
                return 0;
            }
        }
    }
    const p = sys.getcwdAlloc(sh.allocator) catch {
        sh.errPrint("pwd: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        return 1;
    };
    defer sh.allocator.free(p);
    const line = std.fmt.allocPrint(sh.allocator, "{s}\n", .{p}) catch return 1;
    defer sh.allocator.free(line);
    _ = sh.writeOut(line);
    return 0;
}

pub fn umask(sh: *Shell, args: []const []const u8) i32 {
    const symbolic = args.len > 1 and std.mem.eql(u8, args[1], "-S");
    var val: ?[]const u8 = null;
    for (args[1..]) |a| {
        if (!std.mem.eql(u8, a, "-S")) {
            val = a;
            break;
        }
    }
    if (val == null) {
        const cur = sys.setUmask(0);
        _ = sys.setUmask(cur);
        if (symbolic) {
            var ubuf: [3]u8 = undefined;
            var gbuf: [3]u8 = undefined;
            var obuf: [3]u8 = undefined;
            const u = fmtPerm(~cur >> 6, &ubuf);
            const g = fmtPerm(~cur >> 3, &gbuf);
            const o = fmtPerm(~cur, &obuf);
            const line = std.fmt.allocPrint(sh.allocator, "u={s},g={s},o={s}\n", .{ u, g, o }) catch return 1;
            defer sh.allocator.free(line);
            _ = sh.writeOut(line);
        } else {
            var buf: [16]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{o:0>4}\n", .{cur}) catch return 1;
            _ = sh.writeOut(line);
        }
        return 0;
    }
    const m = std.fmt.parseInt(u32, val.?, 8) catch {
        sh.errPrint("umask: {s}: only octal masks are supported for now", .{val.?});
        return 2;
    };
    if (m > 0o777) {
        sh.errPrint("umask: {s}: only octal masks are supported for now", .{val.?});
        return 2;
    }
    _ = sys.setUmask(m);
    return 0;
}

fn fmtPerm(bits: u32, buf: *[3]u8) []const u8 {
    var n: usize = 0;
    if (bits & 4 != 0) {
        buf[n] = 'r';
        n += 1;
    }
    if (bits & 2 != 0) {
        buf[n] = 'w';
        n += 1;
    }
    if (bits & 1 != 0) {
        buf[n] = 'x';
        n += 1;
    }
    return buf[0..n];
}
