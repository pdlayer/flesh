//! Jobs: background commands, process groups, terminal hand-over, and stopped jobs.

const std = @import("std");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const Shell = shell_mod.Shell;

pub const Proc = struct {
    pid: i32,
    status: ?i32 = null,
    stopped: bool = false,
};

pub const JobState = union(enum) {
    running,
    stopped,
    done: i32,
};

pub const Job = struct {
    id: usize = 0,
    pgid: i32,
    procs: std.ArrayList(Proc) = .empty,
    desc: []u8,

    pub fn init(allocator: std.mem.Allocator, pgid: i32, pids: []const i32, desc: []const u8) !Job {
        var procs: std.ArrayList(Proc) = .empty;
        errdefer procs.deinit(allocator);
        try procs.ensureTotalCapacity(allocator, pids.len);
        for (pids) |pid| {
            procs.appendAssumeCapacity(.{ .pid = pid });
        }
        const desc_dup = try allocator.dupe(u8, desc);
        return .{
            .pgid = pgid,
            .procs = procs,
            .desc = desc_dup,
        };
    }

    pub fn deinit(self: *Job, allocator: std.mem.Allocator) void {
        self.procs.deinit(allocator);
        allocator.free(self.desc);
    }

    pub fn state(self: *const Job) JobState {
        var all_done = true;
        var all_stopped_or_done = true;
        for (self.procs.items) |p| {
            if (p.status == null) {
                all_done = false;
                if (!p.stopped) all_stopped_or_done = false;
            }
        }
        if (all_done) {
            const last = if (self.procs.items.len > 0) (self.procs.items[self.procs.items.len - 1].status orelse 0) else 0;
            return .{ .done = last };
        }
        if (all_stopped_or_done) return .stopped;
        return .running;
    }

    pub fn lastPid(self: *const Job) i32 {
        if (self.procs.items.len == 0) return 0;
        return self.procs.items[self.procs.items.len - 1].pid;
    }

    pub fn update(self: *Job, pid: i32, raw: u32) bool {
        for (self.procs.items) |*p| {
            if (p.pid == pid) {
                if (std.c.W.IFSTOPPED(raw)) {
                    p.stopped = true;
                } else if (raw == 0xffff) {
                    p.stopped = false;
                } else {
                    p.stopped = false;
                    p.status = sys.decodeStatus(raw);
                }
                return true;
            }
        }
        return false;
    }
};

pub fn describeState(allocator: std.mem.Allocator, st: JobState) ![]u8 {
    return switch (st) {
        .running => try allocator.dupe(u8, "Running"),
        .stopped => try allocator.dupe(u8, "Stopped"),
        .done => |code| blk: {
            if (code == 0) break :blk try allocator.dupe(u8, "Done");
            if (code > 128) {
                const sig = code - 128;
                if (sig == @backingInt(std.c.SIG.INT)) break :blk try allocator.dupe(u8, "Interrupt");
                if (sig == @backingInt(std.c.SIG.KILL)) break :blk try allocator.dupe(u8, "Killed");
                if (sig == @backingInt(std.c.SIG.TERM)) break :blk try allocator.dupe(u8, "Terminated");
                if (sig == @backingInt(std.c.SIG.HUP)) break :blk try allocator.dupe(u8, "Hangup");
                if (sig == @backingInt(std.c.SIG.SEGV)) break :blk try allocator.dupe(u8, "Segmentation fault");
                if (sig == @backingInt(std.c.SIG.PIPE)) break :blk try allocator.dupe(u8, "Broken pipe");
                if (sig == @backingInt(std.c.SIG.ABRT)) break :blk try allocator.dupe(u8, "Aborted");
                break :blk try std.fmt.allocPrint(allocator, "Signal {d}", .{sig});
            }
            break :blk try std.fmt.allocPrint(allocator, "Exit {d}", .{code});
        },
    };
}

pub fn initJobControl(sh: *Shell) void {
    const tty = sys.saveFd(0) orelse return;
    if (!sys.isattyFd(tty)) {
        sys.close(tty);
        return;
    }
    while (true) {
        const fg = sys.tcGetPgrp(tty);
        if (fg < 0 or fg == sys.getPgrp()) break;
        sys.killPid(-sys.getPgrp(), @backingInt(std.c.SIG.TTIN)) catch {};
    }
    sys.ignoreSignal(@backingInt(std.c.SIG.TSTP));
    sys.ignoreSignal(@backingInt(std.c.SIG.TTIN));
    sys.ignoreSignal(@backingInt(std.c.SIG.TTOU));
    const pid = sys.getpid();
    if (sys.getPgrp() != pid) {
        sys.setPgid(0, 0);
    }
    sh.shell_pgid = sys.getPgrp();
    sys.tcSetPgrp(tty, sh.shell_pgid);
    sh.termios = sys.tcGetAttr(tty);
    sh.tty_fd = tty;
    sh.opts.monitor = true;
}

pub fn spawn(sh: *Shell, pgid: *i32, foreground: bool) !i32 {
    const jc = sh.jobControl();
    const pid = try sys.fork();
    if (pid == 0) {
        if (jc) {
            sys.setPgid(0, pgid.*);
            if (foreground) {
                sys.tcSetPgrp(sh.tty_fd, sys.getPgrp());
            }
            sys.defaultSignal(@backingInt(std.c.SIG.TSTP));
            sys.defaultSignal(@backingInt(std.c.SIG.TTIN));
            sys.defaultSignal(@backingInt(std.c.SIG.TTOU));
        }
        return 0;
    }
    if (pgid.* == 0) pgid.* = pid;
    if (jc) sys.setPgid(pid, pgid.*);
    return pid;
}

fn nextJobId(sh: *const Shell) usize {
    var max_id: usize = 0;
    for (sh.jobs.items) |j| {
        if (j.id > max_id) max_id = j.id;
    }
    return max_id + 1;
}

pub fn addBackgroundJob(sh: *Shell, job_in: Job) !usize {
    var job = job_in;
    job.id = nextJobId(sh);
    const id = job.id;
    sh.last_bg = job.lastPid();
    try sh.jobs.append(sh.allocator, job);
    return id;
}

pub const PipelineWait = struct {
    last: i32,
    statuses: []i32,
};

pub fn waitForeground(sh: *Shell, job_in: Job) i32 {
    const res = waitForegroundPipeline(sh, job_in);
    sh.allocator.free(res.statuses);
    return res.last;
}

pub fn waitForegroundPipeline(sh: *Shell, job_in: Job) PipelineWait {
    var job = job_in;
    if (!sh.jobControl()) {
        var st: i32 = 0;
        const statuses = sh.allocator.alloc(i32, job.procs.items.len) catch {
            for (job.procs.items) |*p| {
                st = p.status orelse sys.waitPid(p.pid);
                p.status = st;
            }
            job.deinit(sh.allocator);
            return .{ .last = st, .statuses = &.{} };
        };
        for (job.procs.items, 0..) |*p, idx| {
            st = p.status orelse sys.waitPid(p.pid);
            p.status = st;
            statuses[idx] = st;
        }
        job.deinit(sh.allocator);
        return .{ .last = st, .statuses = statuses };
    }

    sys.tcSetPgrp(sh.tty_fd, job.pgid);
    var stop_sig: i32 = @backingInt(std.c.SIG.TSTP);
    for (job.procs.items) |p| {
        if (p.status != null) continue;
        if (sys.waitpidRaw(p.pid, std.c.W.UNTRACED)) |res| {
            if (std.c.W.IFSTOPPED(res.raw_status)) {
                stop_sig = @intCast(@backingInt(std.c.W.STOPSIG(res.raw_status)));
            }
            _ = job.update(p.pid, res.raw_status);
        } else {
            for (job.procs.items) |*pr| {
                if (pr.pid == p.pid) pr.status = 127;
            }
        }
    }
    sys.tcSetPgrp(sh.tty_fd, sh.shell_pgid);
    if (sh.termios) |t| sys.tcSetAttr(sh.tty_fd, t);

    const statuses: []i32 = sh.allocator.alloc(i32, job.procs.items.len) catch &.{};
    switch (job.state()) {
        .stopped => {
            if (job.id == 0) job.id = nextJobId(sh);
            const msg = std.fmt.allocPrint(sh.allocator, "\n[{d}]+  Stopped                 {s}\n", .{ job.id, job.desc }) catch null;
            if (msg) |m| {
                defer sh.allocator.free(m);
                sys.writeAll(2, m) catch {};
            }
            const st = 128 + stop_sig;
            for (job.procs.items, 0..) |p, idx| {
                if (idx < statuses.len) statuses[idx] = p.status orelse st;
            }
            sh.jobs.append(sh.allocator, job) catch job.deinit(sh.allocator);
            return .{ .last = st, .statuses = statuses };
        },
        .done => |st| {
            if (st == 128 + @backingInt(std.c.SIG.INT)) {
                sys.writeAll(2, "\n") catch {};
            }
            for (job.procs.items, 0..) |p, idx| {
                if (idx < statuses.len) statuses[idx] = p.status orelse 0;
            }
            job.deinit(sh.allocator);
            return .{ .last = st, .statuses = statuses };
        },
        .running => {
            job.deinit(sh.allocator);
            return .{ .last = 0, .statuses = statuses };
        },
    }
}

pub fn reapJobs(sh: *Shell) void {
    while (sys.waitpidRaw(-1, std.c.W.NOHANG | std.c.W.UNTRACED | std.c.W.CONTINUED)) |res| {
        for (sh.jobs.items) |*j| {
            if (j.update(res.pid, res.raw_status)) break;
        }
    }
}

pub fn notifyJobs(sh: *Shell) void {
    reapJobs(sh);
    var wi: usize = 0;
    for (sh.jobs.items) |*j| {
        switch (j.state()) {
            .done => |st| {
                const desc_st = describeState(sh.allocator, .{ .done = st }) catch null;
                if (desc_st) |ds| {
                    defer sh.allocator.free(ds);
                    const line = std.fmt.allocPrint(sh.allocator, "[{d}]   {s: <24}{s}\n", .{ j.id, ds, j.desc }) catch null;
                    if (line) |l| {
                        defer sh.allocator.free(l);
                        sys.writeAll(2, l) catch {};
                    }
                }
                j.deinit(sh.allocator);
            },
            else => {
                sh.jobs.items[wi] = j.*;
                wi += 1;
            },
        }
    }
    sh.jobs.shrinkRetainingCapacity(wi);
}

pub const FindJobError = error{ NoSuchJob, AmbiguousJob };

pub fn findJob(sh: *const Shell, spec: []const u8) FindJobError!usize {
    if (sh.jobs.items.len == 0) return error.NoSuchJob;
    const body = if (spec.len > 0 and spec[0] == '%') spec[1..] else spec;
    const n = sh.jobs.items.len;
    if (body.len == 0 or std.mem.eql(u8, body, "%") or std.mem.eql(u8, body, "+")) {
        return n - 1;
    }
    if (std.mem.eql(u8, body, "-")) {
        return if (n >= 2) n - 2 else 0;
    }
    if (std.fmt.parseInt(usize, body, 10)) |id| {
        for (sh.jobs.items, 0..) |j, idx| {
            if (j.id == id) return idx;
        }
        return error.NoSuchJob;
    } else |_| {}

    var found: ?usize = null;
    for (sh.jobs.items, 0..) |j, idx| {
        const hit = if (body[0] == '?')
            std.mem.indexOf(u8, j.desc, body[1..]) != null
        else
            std.mem.startsWith(u8, j.desc, body);
        if (hit) {
            if (found != null) return error.AmbiguousJob;
            found = idx;
        }
    }
    return found orelse error.NoSuchJob;
}

pub fn continueJob(sh: *Shell, idx: usize, foreground: bool) i32 {
    var job = sh.jobs.orderedRemove(idx);
    if (foreground) {
        const msg = std.fmt.allocPrint(sh.allocator, "{s}\n", .{job.desc}) catch null;
        if (msg) |m| {
            defer sh.allocator.free(m);
            sys.writeAll(1, m) catch {};
        }
    } else {
        const msg = std.fmt.allocPrint(sh.allocator, "[{d}] {s} &\n", .{ job.id, job.desc }) catch null;
        if (msg) |m| {
            defer sh.allocator.free(m);
            sys.writeAll(1, m) catch {};
        }
    }
    if (foreground and sh.jobControl()) {
        sys.tcSetPgrp(sh.tty_fd, job.pgid);
    }
    const target = if (sh.jobControl()) -job.pgid else job.pgid;
    sys.killPid(target, @backingInt(std.c.SIG.CONT)) catch {};
    for (job.procs.items) |*p| p.stopped = false;
    if (foreground) {
        return waitForeground(sh, job);
    }
    sh.last_bg = job.lastPid();
    sh.jobs.append(sh.allocator, job) catch job.deinit(sh.allocator);
    return 0;
}

pub fn waitPidJob(sh: *Shell, pid: i32) ?i32 {
    var found_idx: ?usize = null;
    for (sh.jobs.items, 0..) |j, idx| {
        for (j.procs.items) |p| {
            if (p.pid == pid) {
                found_idx = idx;
                break;
            }
        }
        if (found_idx != null) break;
    }
    const idx = found_idx orelse return null;
    var known: ?i32 = null;
    for (sh.jobs.items[idx].procs.items) |p| {
        if (p.pid == pid) {
            known = p.status;
            break;
        }
    }
    const st = known orelse blk: {
        const s = sys.waitPid(pid);
        for (sh.jobs.items[idx].procs.items) |*p| {
            if (p.pid == pid) p.status = s;
        }
        break :blk s;
    };
    if (sh.jobs.items[idx].state() == .done) {
        var removed = sh.jobs.orderedRemove(idx);
        removed.deinit(sh.allocator);
    }
    return st;
}

pub fn waitJobIndex(sh: *Shell, idx: usize) i32 {
    const pids = sh.allocator.alloc(i32, sh.jobs.items[idx].procs.items.len) catch return 127;
    defer sh.allocator.free(pids);
    for (sh.jobs.items[idx].procs.items, 0..) |p, i| pids[i] = p.pid;
    var st: i32 = 0;
    for (pids) |pid| {
        st = waitPidJob(sh, pid) orelse 127;
    }
    return st;
}

/// Waits for any one background job, like `wait -n`. Returns null when there
/// is nothing left to wait for.
pub fn waitAnyJob(sh: *Shell) ?i32 {
    var idx: usize = 0;
    while (idx < sh.jobs.items.len) : (idx += 1) {
        for (sh.jobs.items[idx].procs.items) |p| {
            if (p.status) |s| {
                if (sh.jobs.items[idx].state() == .done) {
                    var removed = sh.jobs.orderedRemove(idx);
                    removed.deinit(sh.allocator);
                }
                return s;
            }
        }
    }
    while (true) {
        const wr = sys.waitAny() orelse return null;
        var found: ?usize = null;
        for (sh.jobs.items, 0..) |j, i| {
            for (j.procs.items) |p| {
                if (p.pid == wr.pid) {
                    found = i;
                    break;
                }
            }
            if (found != null) break;
        }
        const i = found orelse continue;
        for (sh.jobs.items[i].procs.items) |*p| {
            if (p.pid == wr.pid) {
                p.stopped = false;
                p.status = wr.status;
            }
        }
        if (sh.jobs.items[i].state() == .done) {
            var removed = sh.jobs.orderedRemove(i);
            removed.deinit(sh.allocator);
        }
        return wr.status;
    }
}

pub fn waitAllJobs(sh: *Shell) void {
    var pids: std.ArrayList(i32) = .empty;
    defer pids.deinit(sh.allocator);
    for (sh.jobs.items) |j| {
        if (j.state() == .stopped) continue;
        for (j.procs.items) |p| {
            if (p.status == null) pids.append(sh.allocator, p.pid) catch {};
        }
    }
    for (pids.items) |pid| {
        _ = waitPidJob(sh, pid);
    }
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
}

pub fn hasStoppedJobs(sh: *const Shell) bool {
    for (sh.jobs.items) |j| {
        if (j.state() == .stopped) return true;
    }
    return false;
}
