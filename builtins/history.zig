//! `history` and `fc` builtins.

const std = @import("std");
const sys = @import("../sys.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

pub fn history(sh: *Shell, args: []const []const u8) i32 {
    const h = if (sh.history) |*hi| hi else return reg.usage(sh, "history", "no history in a non-interactive shell");
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "-c")) {
            h.clearView();
            return 0;
        }
        if ((std.fmt.parseInt(usize, args[1], 10) catch null) == null) {
            sh.errPrint("history: {s}: number expected", .{args[1]});
            return 2;
        }
    }
    h.sync();
    const cmds = h.commandList();
    const count: usize = if (args.len > 1) (std.fmt.parseInt(usize, args[1], 10) catch cmds.len) else cmds.len;
    const start = if (cmds.len > count) cmds.len - count else 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (cmds[start..], start..) |c, idx| {
        const hdr = std.fmt.allocPrint(sh.allocator, "{d: >5}  ", .{idx + 1}) catch continue;
        defer sh.allocator.free(hdr);
        out.appendSlice(sh.allocator, hdr) catch {};
        for (c) |ch| {
            if (ch == '\n') {
                out.appendSlice(sh.allocator, "\n       ") catch {};
            } else {
                out.append(sh.allocator, ch) catch {};
            }
        }
        out.append(sh.allocator, '\n') catch {};
    }
    _ = sh.writeOut(out.items);
    return 0;
}

fn fcFind(cmds: []const []u8, spec: []const u8) ?usize {
    if (cmds.len == 0) return null;
    const last = cmds.len - 1;
    if (std.fmt.parseInt(i64, spec, 10)) |n| {
        if (n == 0) return last;
        if (n > 0) return @min(@as(usize, @intCast(n - 1)), last);
        const abs_n: usize = @intCast(-n);
        return if (cmds.len > abs_n) cmds.len - abs_n else 0;
    } else |_| {}
    var idx = cmds.len;
    while (idx > 0) {
        idx -= 1;
        if (std.mem.startsWith(u8, cmds[idx], spec)) return idx;
    }
    return null;
}

pub fn fc(sh: *Shell, args: []const []const u8) i32 {
    var list = false;
    var numbers = true;
    var reverse = false;
    var again = false;
    var editor_opt: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (a.len <= 1 or a[0] != '-' or (std.fmt.parseInt(i64, a[1..], 10) catch null) != null) break;
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            switch (a[k]) {
                'l' => list = true,
                'n' => numbers = false,
                'r' => reverse = true,
                's' => again = true,
                'e' => {
                    if (k + 1 < a.len) {
                        editor_opt = a[k + 1 ..];
                    } else {
                        i += 1;
                        if (i >= args.len) return reg.usage(sh, "fc", "-e: option requires an argument");
                        editor_opt = args[i];
                    }
                    break;
                },
                else => {
                    sh.errPrint("fc: -{c}: invalid option", .{a[k]});
                    return 2;
                },
            }
        }
    }
    if (editor_opt != null and std.mem.eql(u8, editor_opt.?, "-")) again = true;

    const h = if (sh.history) |*hi| hi else return reg.usage(sh, "fc", "no history in a non-interactive shell");
    h.sync();
    const cmds = h.commandList();
    const rest = args[i..];

    if (again) {
        var subs_end: usize = 0;
        while (subs_end < rest.len and std.mem.indexOfScalar(u8, rest[subs_end], '=') != null) : (subs_end += 1) {}
        const spec = if (subs_end < rest.len) rest[subs_end] else "-1";
        const idx = fcFind(cmds, spec) orelse {
            sh.errMsg("fc: no command found");
            return 1;
        };
        var cmd = sh.allocator.dupe(u8, cmds[idx]) catch return 1;
        defer sh.allocator.free(cmd);
        for (rest[0..subs_end]) |sub| {
            const eq = std.mem.indexOfScalar(u8, sub, '=').?;
            const old = sub[0..eq];
            const new = sub[eq + 1 ..];
            if (old.len > 0) {
                const replaced = std.mem.replaceOwned(u8, sh.allocator, cmd, old, new) catch return 1;
                sh.allocator.free(cmd);
                cmd = replaced;
            }
        }
        const line = std.fmt.allocPrint(sh.allocator, "{s}\n", .{cmd}) catch return 1;
        defer sh.allocator.free(line);
        _ = sh.writeOut(line);
        if (sh.history_line) |hl| sh.allocator.free(hl);
        sh.history_line = sh.allocator.dupe(u8, cmd) catch null;
        return sh.runSource(cmd);
    }

    const first_spec = if (rest.len > 0) rest[0] else (if (list) "-16" else "-1");
    const first = fcFind(cmds, first_spec) orelse {
        sh.errMsg("fc: history specification out of range");
        return 1;
    };
    const last: usize = if (rest.len > 1)
        (fcFind(cmds, rest[1]) orelse {
            sh.errMsg("fc: history specification out of range");
            return 1;
        })
    else if (list)
        cmds.len - 1
    else
        first;

    var range: std.ArrayList(usize) = .empty;
    defer range.deinit(sh.allocator);
    if (first <= last) {
        var n = first;
        while (n <= last) : (n += 1) range.append(sh.allocator, n) catch return 1;
    } else {
        var n = first;
        while (true) {
            range.append(sh.allocator, n) catch return 1;
            if (n == last) break;
            n -= 1;
        }
    }
    if (reverse) std.mem.reverse(usize, range.items);

    if (list) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (range.items) |n| {
            if (numbers) {
                const p = std.fmt.allocPrint(sh.allocator, "{d}\t ", .{n + 1}) catch continue;
                defer sh.allocator.free(p);
                out.appendSlice(sh.allocator, p) catch {};
            } else {
                out.appendSlice(sh.allocator, "\t ") catch {};
            }
            for (cmds[n]) |ch| {
                if (ch == '\n') out.appendSlice(sh.allocator, "\n\t ") catch {} else out.append(sh.allocator, ch) catch {};
            }
            out.append(sh.allocator, '\n') catch {};
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    const editor: []const u8 = editor_opt orelse
        (if (sh.getVarSlice("FCEDIT")) |e| (if (e.len > 0) e else null) else null) orelse
        (if (sh.getVarSlice("EDITOR")) |e| (if (e.len > 0) e else null) else null) orelse
        "vi";

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(sh.allocator);
    for (range.items) |n| {
        text.appendSlice(sh.allocator, cmds[n]) catch return 1;
        text.append(sh.allocator, '\n') catch return 1;
    }

    const tmp_path = createFcTemp(sh.allocator, text.items) catch {
        sh.errMsg("fc: cannot create temp file");
        return 1;
    };
    defer {
        const z = sys.cstr(sh.allocator, tmp_path) catch null;
        if (z) |zs| {
            defer sh.allocator.free(zs);
            _ = std.c.unlink(zs.ptr);
        }
        sh.allocator.free(tmp_path);
    }

    const q = vars_cmd.shellQuote(sh.allocator, tmp_path) catch return 1;
    defer sh.allocator.free(q);
    const run_ed = std.fmt.allocPrint(sh.allocator, "{s} {s}", .{ editor, q }) catch return 1;
    defer sh.allocator.free(run_ed);
    const st = sh.runSource(run_ed);
    if (st != 0) return st;

    const fd = sys.openPath(sh.allocator, tmp_path, .{ .ACCMODE = .RDONLY }) catch return 1;
    const edited = blk: {
        defer sys.close(fd);
        break :blk sys.readToEnd(sh.allocator, fd) catch return 1;
    };
    defer sh.allocator.free(edited);

    if (std.mem.trim(u8, edited, " \t\r\n").len == 0) return 0;
    _ = sh.writeOut(edited);
    if (sh.history_line) |hl| sh.allocator.free(hl);
    sh.history_line = sh.allocator.dupe(u8, std.mem.trimEnd(u8, edited, "\r\n")) catch null;
    return sh.runSource(edited);
}

fn createFcTemp(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const pid = sys.getpid();
    var rng_bytes: [8]u8 = undefined;
    var attempt: u32 = 0;
    while (attempt < 32) : (attempt += 1) {
        if (sys.openPath(allocator, "/dev/urandom", .{ .ACCMODE = .RDONLY })) |ufd| {
            defer sys.close(ufd);
            _ = sys.readSome(ufd, &rng_bytes) catch {};
        } else |_| {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
            const v: u64 = @as(u64, @bitCast(@as(i64, ts.nsec))) ^ (@as(u64, @intCast(pid)) << 32) ^ (@as(u64, attempt) *% 0x9e3779b97f4a7c15);
            std.mem.writeInt(u64, &rng_bytes, v, .little);
        }
        const path = try std.fmt.allocPrint(allocator, "/tmp/flesh-fc-{d}-{x:0>16}", .{ pid, std.mem.readInt(u64, &rng_bytes, .big) });
        const z = try sys.cstr(allocator, path);
        defer allocator.free(z);
        const fd = std.c.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.posix.mode_t, 0o600));
        if (fd < 0) {
            allocator.free(path);
            continue;
        }
        defer _ = std.c.close(fd);
        try sys.writeAll(fd, text);
        return path;
    }
    return error.TempFileFailed;
}

test "fc temp is private and unique" {
    const a = std.testing.allocator;
    const p1 = try createFcTemp(a, "echo one\n");
    defer {
        const z = sys.cstr(a, p1) catch unreachable;
        defer a.free(z);
        _ = std.c.unlink(z.ptr);
        a.free(p1);
    }
    const p2 = try createFcTemp(a, "echo two\n");
    defer {
        const z = sys.cstr(a, p2) catch unreachable;
        defer a.free(z);
        _ = std.c.unlink(z.ptr);
        a.free(p2);
    }
    try std.testing.expect(!std.mem.eql(u8, p1, p2));
    const st = sys.statPath(a, p1).?;
    try std.testing.expectEqual(@as(u16, 0o600), st.mode & 0o777);
}
