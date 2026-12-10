//! Job control builtins: `jobs`, `fg`, `bg`, `kill`, `wait`.

const std = @import("std");
const sys = @import("../sys.zig");
const jobs_mod = @import("../jobs.zig");
const shell_mod = @import("../shell.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

pub fn jobs(sh: *Shell, args: []const []const u8) i32 {
    var long = false;
    var pids_only = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-l")) long = true else if (std.mem.eql(u8, a, "-p")) pids_only = true;
    }
    jobs_mod.reapJobs(sh);
    const n = sh.jobs.items.len;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);

    for (sh.jobs.items, 0..) |j, i| {
        if (pids_only) {
            const line = std.fmt.allocPrint(sh.allocator, "{d}\n", .{j.pgid}) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
            continue;
        }
        const mark: u8 = if (i + 1 == n) '+' else if (i + 2 == n) '-' else ' ';
        const st_str = jobs_mod.describeState(sh.allocator, j.state()) catch continue;
        defer sh.allocator.free(st_str);
        const line = if (long)
            std.fmt.allocPrint(sh.allocator, "[{d}]{c} {d} {s: <24}{s}\n", .{ j.id, mark, j.pgid, st_str, j.desc }) catch continue
        else
            std.fmt.allocPrint(sh.allocator, "[{d}]{c} {s: <24}{s}\n", .{ j.id, mark, st_str, j.desc }) catch continue;
        defer sh.allocator.free(line);
        out.appendSlice(sh.allocator, line) catch {};
    }
    _ = sh.writeOut(out.items);

    var wi: usize = 0;
    for (sh.jobs.items) |*j| {
        if (j.state() == .done) {
            j.deinit(sh.allocator);
        } else {
            sh.jobs.items[wi] = j.*;
            wi += 1;
        }
    }
    sh.jobs.shrinkRetainingCapacity(wi);
    return 0;
}

fn resumeJob(sh: *Shell, args: []const []const u8, foreground: bool) i32 {
    const name = args[0];
    if (!sh.jobControl()) return reg.usage(sh, name, "no job control");
    const spec = if (args.len > 1) args[1] else "%+";
    const idx = jobs_mod.findJob(sh, spec) catch |e| {
        sh.errPrint("{s}: {s}: {s}", .{ name, spec, if (e == error.AmbiguousJob) "ambiguous job" else "no such job" });
        return 1;
    };
    return jobs_mod.continueJob(sh, idx, foreground);
}

pub fn fg(sh: *Shell, args: []const []const u8) i32 {
    return resumeJob(sh, args, true);
}

pub fn bg(sh: *Shell, args: []const []const u8) i32 {
    return resumeJob(sh, args, false);
}

pub fn kill(sh: *Shell, args: []const []const u8) i32 {
    var sig: i32 = @backingInt(std.c.SIG.TERM);
    var rest = args[1..];
    if (rest.len == 0) return reg.usage(sh, "kill", "usage: kill [-s signal | -signal] pid | %job ...");

    if (std.mem.eql(u8, rest[0], "-l") or std.mem.eql(u8, rest[0], "-L")) {
        if (rest.len > 1) {
            const st = rest[1];
            if (std.fmt.parseInt(i32, st, 10)) |num_in| {
                const n = if (num_in > 128) num_in - 128 else num_in;
                const name = (sys.signalName(sh.allocator, n) catch null) orelse {
                    sh.errPrint("kill: {s}: unknown signal", .{st});
                    return 2;
                };
                defer sh.allocator.free(name);
                const line = std.fmt.allocPrint(sh.allocator, "{s}\n", .{name}) catch return 1;
                defer sh.allocator.free(line);
                _ = sh.writeOut(line);
                return 0;
            } else |_| {
                const n = sys.signalNumber(st) orelse {
                    sh.errPrint("kill: {s}: unknown signal", .{st});
                    return 2;
                };
                const line = std.fmt.allocPrint(sh.allocator, "{d}\n", .{n}) catch return 1;
                defer sh.allocator.free(line);
                _ = sh.writeOut(line);
                return 0;
            }
        }
        const all = sys.allSignals(sh.allocator) catch return 1;
        defer {
            for (all) |s| sh.allocator.free(s.name);
            sh.allocator.free(all);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (all, 0..) |s, i| {
            if (i > 0) out.append(sh.allocator, ' ') catch {};
            out.appendSlice(sh.allocator, s.name) catch {};
        }
        out.append(sh.allocator, '\n') catch {};
        _ = sh.writeOut(out.items);
        return 0;
    } else if (std.mem.eql(u8, rest[0], "-s") or std.mem.eql(u8, rest[0], "-n")) {
        if (rest.len < 2) return reg.usage(sh, "kill", "signal name expected");
        sig = sys.signalNumber(rest[1]) orelse {
            sh.errPrint("kill: {s}: unknown signal", .{rest[1]});
            return 2;
        };
        rest = rest[2..];
    } else if (std.mem.eql(u8, rest[0], "--")) {
        rest = rest[1..];
    } else if (rest[0].len > 1 and rest[0][0] == '-') {
        const body = rest[0][1..];
        const parsed = std.fmt.parseInt(i32, body, 10) catch null;
        if (parsed == null or (parsed.? < 65 and rest.len > 1)) {
            sig = sys.signalNumber(body) orelse {
                sh.errPrint("kill: {s}: unknown signal", .{body});
                return 2;
            };
            rest = rest[1..];
        }
    }

    if (rest.len == 0) return reg.usage(sh, "kill", "process id expected");

    var st: i32 = 0;
    for (rest) |target| {
        const is_job = target.len > 0 and target[0] == '%';
        var pids: std.ArrayList(i32) = .empty;
        defer pids.deinit(sh.allocator);
        if (is_job) {
            const idx = jobs_mod.findJob(sh, target) catch |e| {
                sh.errPrint("kill: {s}: {s}", .{ target, if (e == error.AmbiguousJob) "ambiguous job" else "no such job" });
                st = 1;
                continue;
            };
            const j = &sh.jobs.items[idx];
            if (sh.jobControl()) {
                pids.append(sh.allocator, -j.pgid) catch {};
            } else {
                for (j.procs.items) |p| pids.append(sh.allocator, p.pid) catch {};
            }
        } else {
            const pid = std.fmt.parseInt(i32, target, 10) catch {
                sh.errPrint("kill: {s}: arguments must be process or job IDs", .{target});
                st = 1;
                continue;
            };
            pids.append(sh.allocator, pid) catch {};
        }

        for (pids.items) |pid| {
            sys.killPid(pid, sig) catch {
                sh.errPrint("kill: ({d}) - {s}", .{ pid, sys.strerrorSlice(sys.errnoCode()) });
                st = 1;
                continue;
            };
            if (is_job and
                sig != @backingInt(std.c.SIG.CONT) and
                sig != @backingInt(std.c.SIG.STOP) and
                sig != @backingInt(std.c.SIG.TSTP) and
                sig != @backingInt(std.c.SIG.TTIN) and
                sig != @backingInt(std.c.SIG.TTOU))
            {
                sys.killPid(pid, @backingInt(std.c.SIG.CONT)) catch {};
            }
        }
    }
    return st;
}

pub fn wait(sh: *Shell, args: []const []const u8) i32 {
    var any = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-n")) {
            any = true;
        } else if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        } else break;
    }
    if (any) {
        if (i >= args.len) {
            const st = jobs_mod.waitAnyJob(sh) orelse 127;
            return st;
        }
        // `wait -n pid...` waits for one of the listed jobs.
        for (args[i..]) |a| {
            if (a.len > 0 and a[0] == '%') {
                if (jobs_mod.findJob(sh, a)) |idx| return jobs_mod.waitJobIndex(sh, idx) else |_| return 127;
            }
            const pid = std.fmt.parseInt(i32, a, 10) catch {
                sh.errPrint("wait: {s}: not a process id", .{a});
                return 2;
            };
            if (jobs_mod.waitPidJob(sh, pid)) |st| return st;
        }
        return 127;
    }
    if (args.len == 1) {
        jobs_mod.waitAllJobs(sh);
        return 0;
    }
    var st: i32 = 0;
    for (args[1..]) |a| {
        if (a.len > 0 and a[0] == '%') {
            if (jobs_mod.findJob(sh, a)) |idx| {
                st = jobs_mod.waitJobIndex(sh, idx);
            } else |_| {
                st = 127;
            }
            continue;
        }
        const pid = std.fmt.parseInt(i32, a, 10) catch {
            sh.errPrint("wait: {s}: not a process id", .{a});
            st = 2;
            continue;
        };
        st = jobs_mod.waitPidJob(sh, pid) orelse 127;
    }
    return st;
}

pub fn disown(sh: *Shell, args: []const []const u8) i32 {
    var all = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-a") or std.mem.eql(u8, args[i], "-r")) {
            all = true;
        } else if (std.mem.eql(u8, args[i], "-h")) {
            // The job simply stays in the table without a SIGHUP hook, which
            // is already how this shell behaves.
        } else break;
    }
    if (all) {
        for (sh.jobs.items) |*j| j.deinit(sh.allocator);
        sh.jobs.clearRetainingCapacity();
        return 0;
    }
    if (i >= args.len) {
        if (sh.jobs.items.len == 0) {
            sh.errMsg("disown: no current job");
            return 1;
        }
        var removed = sh.jobs.orderedRemove(sh.jobs.items.len - 1);
        removed.deinit(sh.allocator);
        return 0;
    }
    var st: i32 = 0;
    for (args[i..]) |a| {
        const idx = jobs_mod.findJob(sh, a) catch {
            sh.errPrint("disown: {s}: no such job", .{a});
            st = 1;
            continue;
        };
        var removed = sh.jobs.orderedRemove(idx);
        removed.deinit(sh.allocator);
    }
    return st;
}

pub fn suspendCmd(sh: *Shell, args: []const []const u8) i32 {
    _ = args;
    if (sh.opts.interactive and sh.opts.get("monitor") != true) {
        sh.errMsg("suspend: cannot suspend a non-job-control shell");
        return 1;
    }
    sys.killPid(sys.getpid(), @backingInt(std.c.SIG.STOP)) catch {
        sh.errMsg("suspend: cannot suspend shell");
        return 1;
    };
    return 0;
}
