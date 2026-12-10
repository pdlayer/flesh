//! Command execution engine: pipelines, compound commands, simple commands,
//! functions, errexit/ERR trap, and external execve.

const std = @import("std");
const ast = @import("ast.zig");
const sys = @import("sys.zig");
const pattern = @import("pattern.zig");
const arith = @import("arith.zig");
const jobs = @import("jobs.zig");
const traps = @import("traps.zig");
const redirect = @import("redirect.zig");
const bash = @import("bash.zig");
const expand = @import("expand.zig");
const shell_mod = @import("shell.zig");
const Shell = shell_mod.Shell;

pub fn runProgram(sh: *Shell, p: ast.Program) i32 {
    for (p.items) |item| {
        if (item.background) {
            runBackground(sh, item.and_or);
        } else {
            _ = runAndOr(sh, item.and_or);
        }
        traps.runPendingTraps(sh);
        if (sh.flow != .normal) break;
    }
    return sh.status;
}

fn runBackground(sh: *Shell, ao: ast.AndOr) void {
    const jc = sh.jobControl();
    const interactive = sh.opts.interactive;
    var pgid: i32 = 0;
    const pid = jobs.spawn(sh, &pgid, false) catch {
        sh.errPrint("cannot fork: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        sh.status = 2;
        return;
    };
    if (pid == 0) {
        sh.enterChild();
        if (!jc) {
            sys.ignoreSignal(@backingInt(std.c.SIG.INT));
            sys.ignoreSignal(@backingInt(std.c.SIG.QUIT));
            if (sys.openPath(sh.allocator, "/dev/null", .{ .ACCMODE = .RDONLY })) |fd| {
                sys.dup2(fd, 0) catch {};
                sys.close(fd);
            } else |_| {}
        }
        _ = runAndOr(sh, ao);
        sh.exitChild();
    }
    const desc = std.mem.trimEnd(u8, std.mem.trim(u8, sh.current_line, " \t\r\n"), "& \t");
    const job = jobs.Job.init(sh.allocator, pgid, &.{pid}, desc) catch {
        sh.status = 2;
        return;
    };
    const id = jobs.addBackgroundJob(sh, job) catch {
        sh.status = 2;
        return;
    };
    if (interactive) {
        const msg = std.fmt.allocPrint(sh.allocator, "[{d}] {d}\n", .{ id, pid }) catch null;
        if (msg) |m| {
            defer sh.allocator.free(m);
            sys.writeAll(2, m) catch {};
        }
    }
    sh.status = 0;
}

fn runAndOr(sh: *Shell, ao: ast.AndOr) i32 {
    const n = ao.rest.len;
    if (n > 0) sh.errexit_off += 1;
    var st = runPipeline(sh, ao.first);
    if (n > 0) sh.errexit_off -= 1;

    for (ao.rest, 0..) |r, i| {
        if (sh.flow != .normal) return st;
        const should_run = switch (r.op) {
            .@"and" => st == 0,
            .@"or" => st != 0,
        };
        if (should_run) {
            const last = i == n - 1;
            if (!last) sh.errexit_off += 1;
            st = runPipeline(sh, r.pipeline);
            if (!last) sh.errexit_off -= 1;
        }
    }
    sh.status = st;
    return st;
}

fn setPipestatus(sh: *Shell, statuses: []const i32) void {
    if (!sh.opts.arrays) return;
    var arena = std.heap.ArenaAllocator.init(sh.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = a.alloc(Shell.ArrayInitItem, statuses.len) catch return;
    for (statuses, 0..) |s, i| {
        items[i] = .{ .key = null, .val = std.fmt.allocPrint(a, "{d}", .{s}) catch "0" };
    }
    sh.setArray("PIPESTATUS", items, false) catch {};
}

const TimingSnapshot = struct {
    ns: i128,
    user_us: i64,
    sys_us: i64,
};

fn timingSnapshot() TimingSnapshot {
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    _ = std.c.getrusage(@as(c_int, std.c.rusage.CHILDREN), &ru);
    return .{
        .ns = sys.monotonicNanos(),
        .user_us = @as(i64, @intCast(ru.utime.sec)) * 1_000_000 + @as(i64, @intCast(ru.utime.usec)),
        .sys_us = @as(i64, @intCast(ru.stime.sec)) * 1_000_000 + @as(i64, @intCast(ru.stime.usec)),
    };
}

fn fmtFloat(allocator: std.mem.Allocator, v: f64, prec: usize) ![]u8 {
    return switch (prec) {
        0 => std.fmt.allocPrint(allocator, "{d:.0}", .{v}),
        1 => std.fmt.allocPrint(allocator, "{d:.1}", .{v}),
        2 => std.fmt.allocPrint(allocator, "{d:.2}", .{v}),
        3 => std.fmt.allocPrint(allocator, "{d:.3}", .{v}),
        4 => std.fmt.allocPrint(allocator, "{d:.4}", .{v}),
        5 => std.fmt.allocPrint(allocator, "{d:.5}", .{v}),
        else => std.fmt.allocPrint(allocator, "{d:.6}", .{v}),
    };
}

fn appendTimeValue(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    seconds: f64,
    prec: usize,
    long: bool,
) !void {
    if (long) {
        const total = @max(seconds, 0);
        const mins: u64 = @intFromFloat(total / 60.0);
        const rem = total - @as(f64, @floatFromInt(mins)) * 60.0;
        const s = try fmtFloat(allocator, rem, prec);
        defer allocator.free(s);
        const line = try std.fmt.allocPrint(allocator, "{d}m{s}s", .{ mins, s });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    } else {
        const s = try fmtFloat(allocator, @max(seconds, 0), prec);
        defer allocator.free(s);
        try out.appendSlice(allocator, s);
    }
}

fn printTiming(sh: *Shell, before: TimingSnapshot, after: TimingSnapshot, posix: bool) void {
    const format = if (posix)
        "real %2R\nuser %2U\nsys %2S\n"
    else
        sh.getVarSlice("TIMEFORMAT") orelse "real\t%3lR\nuser\t%3lU\nsys\t%3lS\n";
    if (format.len == 0) return;
    const real = @as(f64, @floatFromInt(after.ns - before.ns)) / 1e9;
    const user = @as(f64, @floatFromInt(after.user_us - before.user_us)) / 1e6;
    const sys_time = @as(f64, @floatFromInt(after.sys_us - before.sys_us)) / 1e6;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%') {
            out.append(sh.allocator, format[i]) catch return;
            i += 1;
            continue;
        }
        i += 1;
        if (i < format.len and format[i] == '%') {
            out.append(sh.allocator, '%') catch return;
            i += 1;
            continue;
        }
        var prec: usize = 3;
        const dstart = i;
        while (i < format.len and std.ascii.isDigit(format[i])) : (i += 1) {}
        if (i > dstart) prec = std.fmt.parseInt(usize, format[dstart..i], 10) catch 3;
        var long = false;
        if (i < format.len and format[i] == 'l') {
            long = true;
            i += 1;
        }
        if (i >= format.len) break;
        const conv = format[i];
        i += 1;
        switch (conv) {
            'R' => appendTimeValue(sh.allocator, &out, real, prec, long) catch return,
            'U' => appendTimeValue(sh.allocator, &out, user, prec, long) catch return,
            'S' => appendTimeValue(sh.allocator, &out, sys_time, prec, long) catch return,
            'P' => {
                const pct: f64 = if (real > 0) (user + sys_time) / real * 100 else 0;
                const s = fmtFloat(sh.allocator, pct, 2) catch return;
                defer sh.allocator.free(s);
                out.appendSlice(sh.allocator, s) catch return;
            },
            else => {
                out.append(sh.allocator, '%') catch return;
                out.append(sh.allocator, conv) catch return;
            },
        }
    }
    sys.writeAll(2, out.items) catch {};
}

fn runPipeline(sh: *Shell, pl: ast.Pipeline) i32 {
    if (!pl.timed) return runPipelineInner(sh, pl);
    const before = timingSnapshot();
    const st = runPipelineInner(sh, pl);
    printTiming(sh, before, timingSnapshot(), pl.timed_posix);
    return st;
}

fn runPipelineInner(sh: *Shell, pl: ast.Pipeline) i32 {
    if (pl.commands.len == 0) {
        // A bare `time` measures nothing and succeeds, like bash.
        sh.status = 0;
        return 0;
    }
    if (pl.negated) sh.errexit_off += 1;
    var st: i32 = if (pl.commands.len == 1) blk: {
        const s = runCommand(sh, pl.commands[0], false);
        const set_ps = switch (pl.commands[0]) {
            .simple => true,
            .compound => |c| switch (c.cmd.*) {
                .subshell, .cond, .arith => true,
                else => false,
            },
            .function_def => false,
        };
        if (set_ps) setPipestatus(sh, &.{s});
        break :blk s;
    } else runMulti(sh, pl.commands, pl.pipe_stderr);

    if (pl.negated) {
        sh.errexit_off -= 1;
        st = @intFromBool(st == 0);
    }
    sh.status = st;
    return st;
}

fn runMulti(sh: *Shell, cmds: []const ast.Command, pipe_stderr: []const bool) i32 {
    const n = cmds.len;
    var pids: std.ArrayList(i32) = .empty;
    defer pids.deinit(sh.allocator);
    var pgid: i32 = 0;
    var prev_read: ?i32 = null;

    for (cmds, 0..) |cmd, i| {
        var r: ?i32 = null;
        var w: ?i32 = null;
        if (i < n - 1) {
            if (sys.pipe()) |p| {
                r = p.r;
                w = p.w;
            } else |_| {
                sh.errPrint("cannot create pipe: {s}", .{sys.strerrorSlice(sys.errnoCode())});
                break;
            }
        }
        const both = if (i < pipe_stderr.len) pipe_stderr[i] else false;
        if (jobs.spawn(sh, &pgid, true)) |pid| {
            if (pid == 0) {
                sh.enterChild();
                if (prev_read) |fd| {
                    sys.dup2(fd, 0) catch {};
                    sys.close(fd);
                }
                if (r != null and w != null) {
                    sys.dup2(w.?, 1) catch {};
                    if (both) sys.dup2(w.?, 2) catch {};
                    sys.close(w.?);
                    sys.close(r.?);
                }
                _ = runCommand(sh, cmd, true);
                sh.exitChild();
            } else {
                pids.append(sh.allocator, pid) catch {};
            }
        } else |_| {
            sh.errPrint("cannot fork: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        }
        if (prev_read) |fd| sys.close(fd);
        if (w) |fd| sys.close(fd);
        prev_read = r;
    }
    if (prev_read) |fd| sys.close(fd);

    const desc = std.mem.trim(u8, sh.current_line, " \t\r\n");
    const job = jobs.Job.init(sh.allocator, pgid, pids.items, desc) catch return 1;
    const wait_res = jobs.waitForegroundPipeline(sh, job);
    defer sh.allocator.free(wait_res.statuses);

    setPipestatus(sh, wait_res.statuses);
    var st = wait_res.last;
    if (sh.opts.pipefail) {
        var idx = wait_res.statuses.len;
        while (idx > 0) {
            idx -= 1;
            if (wait_res.statuses[idx] != 0) {
                st = wait_res.statuses[idx];
                break;
            }
        }
    }
    checkErrexit(sh, st);
    return st;
}

fn checkErrexit(sh: *Shell, st: i32) void {
    if (st != 0 and sh.errexit_off == 0 and sh.flow == .normal) {
        if (sh.func_depth == 0 or sh.opts.errtrace) {
            traps.runErrTrap(sh, st);
        }
        if (sh.opts.errexit and sh.flow == .normal) {
            sh.flow = .exit;
            sh.exit_status = st;
        }
    }
}

fn runCommand(sh: *Shell, cmd: ast.Command, in_child: bool) i32 {
    const fd_mark = sh.procsubst_fds.items.len;
    const pid_mark = sh.procsubst_pids.items.len;
    const st: i32 = switch (cmd) {
        .simple => |sc| blk: {
            const s = runSimple(sh, sc, in_child);
            bash.closeProcsubstSince(sh, fd_mark, pid_mark);
            break :blk s;
        },
        .compound => |comp| blk: {
            var rerr: ?[]u8 = null;
            var saved = redirect.applyRedirects(sh, comp.redirects, &rerr) catch {
                bash.closeProcsubstSince(sh, fd_mark, pid_mark);
                if (rerr) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
                sh.status = 1;
                checkErrexit(sh, 1);
                return 1;
            };
            const s = runCompound(sh, comp.cmd.*, in_child);
            saved.restore(sh.allocator);
            bash.closeProcsubstSince(sh, fd_mark, pid_mark);
            break :blk s;
        },
        .function_def => |fd| blk: {
            sh.defineFunction(fd) catch {
                sh.errMsg("out of memory");
                break :blk 1;
            };
            break :blk 0;
        },
    };
    sh.status = st;
    return st;
}

fn runCompound(sh: *Shell, cc: ast.CompoundCommand, in_child: bool) i32 {
    switch (cc) {
        .brace => |p| return runProgram(sh, p),
        .subshell => |p| {
            if (in_child) return runProgram(sh, p);
            var pgid: i32 = 0;
            const pid = jobs.spawn(sh, &pgid, true) catch {
                sh.errPrint("cannot fork: {s}", .{sys.strerrorSlice(sys.errnoCode())});
                return 2;
            };
            if (pid == 0) {
                sh.enterChild();
                _ = runProgram(sh, p);
                sh.exitChild();
            }
            const desc = std.mem.trim(u8, sh.current_line, " \t\r\n");
            const job = jobs.Job.init(sh.allocator, pgid, &.{pid}, desc) catch return 1;
            const st = jobs.waitForeground(sh, job);
            checkErrexit(sh, st);
            return st;
        },
        .@"if" => |iff| {
            for (iff.branches) |br| {
                sh.errexit_off += 1;
                const c = runProgram(sh, br.cond);
                sh.errexit_off -= 1;
                if (sh.flow != .normal) return c;
                if (c == 0) return runProgram(sh, br.body);
            }
            return if (iff.otherwise) |o| runProgram(sh, o) else 0;
        },
        .loop => |lp| {
            sh.loop_depth += 1;
            var st: i32 = 0;
            while (true) {
                sh.errexit_off += 1;
                const c = runProgram(sh, lp.cond);
                sh.errexit_off -= 1;
                if (loopControl(sh)) break;
                if ((c == 0) != (lp.kind == .@"while")) break;
                st = runProgram(sh, lp.body);
                if (loopControl(sh)) break;
            }
            sh.loop_depth -= 1;
            if (sh.flow == .normal) sh.status = st;
            return st;
        },
        .@"for" => |f| {
            var items: [][]u8 = undefined;
            if (f.words) |ws| {
                var eerr: ?[]u8 = null;
                items = expand.expandWords(sh, sh.allocator, ws, &eerr) catch {
                    return expansionFailed(sh, eerr);
                };
            } else {
                items = sh.allocator.alloc([]u8, sh.positional.items.len) catch return 1;
                for (sh.positional.items, 0..) |s, i| {
                    items[i] = sh.allocator.dupe(u8, s) catch "";
                }
            }
            defer {
                for (items) |s| sh.allocator.free(s);
                sh.allocator.free(items);
            }
            sh.loop_depth += 1;
            var st: i32 = 0;
            for (items) |item| {
                sh.setVar(f.@"var", item) catch {
                    if (sh.takeLastVarError()) |m| {
                        defer sh.allocator.free(m);
                        sh.errMsg(m);
                    }
                    st = 1;
                    break;
                };
                st = runProgram(sh, f.body);
                if (loopControl(sh)) break;
            }
            sh.loop_depth -= 1;
            return st;
        },
        .select => |f| {
            var items: [][]u8 = undefined;
            if (f.words) |ws| {
                var eerr: ?[]u8 = null;
                items = expand.expandWords(sh, sh.allocator, ws, &eerr) catch {
                    return expansionFailed(sh, eerr);
                };
            } else {
                items = sh.allocator.alloc([]u8, sh.positional.items.len) catch return 1;
                for (sh.positional.items, 0..) |s, i| {
                    items[i] = sh.allocator.dupe(u8, s) catch "";
                }
            }
            defer {
                for (items) |s| sh.allocator.free(s);
                sh.allocator.free(items);
            }
            var menu: std.ArrayList(u8) = .empty;
            defer menu.deinit(sh.allocator);
            for (items, 0..) |item, i| {
                const line = std.fmt.allocPrint(sh.allocator, "{d}) {s}\n", .{ i + 1, item }) catch continue;
                defer sh.allocator.free(line);
                menu.appendSlice(sh.allocator, line) catch {};
            }
            sys.writeAll(2, menu.items) catch {};
            const ps3 = sh.getVarSlice("PS3") orelse "#? ";
            sh.loop_depth += 1;
            var st: i32 = 0;
            while (true) {
                sys.writeAll(2, ps3) catch {};
                const line = readSelectLine(sh) orelse break;
                defer sh.allocator.free(line);
                const trimmed = std.mem.trimEnd(u8, line, "\r\n");
                var selected: []const u8 = "";
                if (trimmed.len > 0) {
                    const n = std.fmt.parseInt(usize, trimmed, 10) catch 0;
                    if (n >= 1 and n <= items.len) selected = items[n - 1];
                }
                sh.setVar(f.@"var", selected) catch {
                    if (sh.takeLastVarError()) |m| {
                        defer sh.allocator.free(m);
                        sh.errMsg(m);
                    }
                    st = 1;
                    break;
                };
                st = runProgram(sh, f.body);
                if (loopControl(sh)) break;
            }
            sh.loop_depth -= 1;
            if (sh.flow == .normal) sh.status = st;
            return st;
        },
        .cond => |e| {
            var eerr: ?[]u8 = null;
            const st: i32 = if (bash.evalCond(sh, e, &eerr)) |ok|
                @intFromBool(!ok)
            else |_| blk: {
                if (eerr) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
                break :blk 2;
            };
            checkErrexit(sh, st);
            return st;
        },
        .arith => |w| {
            var err_msg: ?[]u8 = null;
            const text = expand.expandString(sh, sh.allocator, w, &err_msg) catch {
                if (err_msg) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("((: {s}", .{m});
                }
                checkErrexit(sh, 1);
                return 1;
            };
            defer sh.allocator.free(text);
            const st: i32 = if (arith.eval(sh, text, &err_msg)) |v|
                @intFromBool(v == 0)
            else |_| blk: {
                if (err_msg) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("((: {s}", .{m});
                }
                break :blk 1;
            };
            checkErrexit(sh, st);
            return st;
        },
        .arith_for => |af| {
            var err_msg: ?[]u8 = null;
            _ = evalArithForPart(sh, af.init, 0, &err_msg) catch {
                if (err_msg) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("for: {s}", .{m});
                }
                checkErrexit(sh, 1);
                return 1;
            };
            sh.loop_depth += 1;
            var st: i32 = 0;
            var arith_err = false;
            while (true) {
                const cv = evalArithForPart(sh, af.cond, 1, &err_msg) catch {
                    if (err_msg) |m| {
                        defer sh.allocator.free(m);
                        sh.errPrint("for: {s}", .{m});
                    }
                    st = 1;
                    arith_err = true;
                    break;
                };
                if (cv == 0) break;
                st = runProgram(sh, af.body);
                if (loopControl(sh)) break;
                _ = evalArithForPart(sh, af.step, 0, &err_msg) catch {
                    if (err_msg) |m| {
                        defer sh.allocator.free(m);
                        sh.errPrint("for: {s}", .{m});
                    }
                    st = 1;
                    arith_err = true;
                    break;
                };
            }
            sh.loop_depth -= 1;
            if (arith_err) checkErrexit(sh, st);
            return st;
        },
        .case => |cs| {
            var eerr: ?[]u8 = null;
            const subject = expand.expandString(sh, sh.allocator, cs.word, &eerr) catch {
                return expansionFailed(sh, eerr);
            };
            defer sh.allocator.free(subject);
            var st: i32 = 0;
            var fall = false;
            for (cs.arms) |arm| {
                var hit = fall;
                if (!hit) {
                    for (arm.patterns) |pat_w| {
                        var perr: ?[]u8 = null;
                        const pat = expand.expandPattern(sh, sh.allocator, pat_w, &perr) catch {
                            return expansionFailed(sh, perr);
                        };
                        defer sh.allocator.free(pat);
                        if (pattern.matchesWith(sh.allocator, pat, subject, sh.opts.matchOpts(true))) {
                            hit = true;
                            break;
                        }
                    }
                }
                fall = false;
                if (hit) {
                    st = runProgram(sh, arm.body);
                    if (sh.flow != .normal) return st;
                    switch (arm.end) {
                        .@"break" => return st,
                        .fall_through => fall = true,
                        .test_next => {},
                    }
                }
            }
            sh.status = st;
            return st;
        },
    }
}

fn evalArithForPart(sh: *Shell, w: ast.Word, empty_val: i64, err_out: *?[]u8) !i64 {
    const t = try expand.expandString(sh, sh.allocator, w, err_out);
    defer sh.allocator.free(t);
    if (std.mem.trim(u8, t, " \t\r\n").len == 0) return empty_val;
    return try arith.eval(sh, t, err_out);
}

fn loopControl(sh: *Shell) bool {
    switch (sh.flow) {
        .normal => return false,
        .@"break" => |n| {
            sh.flow = if (n > 1) .{ .@"break" = n - 1 } else .normal;
            return true;
        },
        .@"continue" => |n| {
            if (n > 1) {
                sh.flow = .{ .@"continue" = n - 1 };
                return true;
            }
            sh.flow = .normal;
            return false;
        },
        .@"return", .exit, .discard => return true,
    }
}

fn readSelectLine(sh: *Shell) ?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var b: [1]u8 = undefined;
    while (true) {
        const n = sys.readSome(0, &b) catch break;
        if (n == 0) break;
        buf.append(sh.allocator, b[0]) catch break;
        if (b[0] == '\n') break;
    }
    if (buf.items.len == 0) {
        buf.deinit(sh.allocator);
        return null;
    }
    return buf.toOwnedSlice(sh.allocator) catch {
        buf.deinit(sh.allocator);
        return null;
    };
}

fn expansionFailed(sh: *Shell, err_msg: ?[]u8) i32 {
    if (err_msg) |m| {
        defer sh.allocator.free(m);
        sh.errMsg(m);
    }
    if (sh.glob_failed) {
        sh.glob_failed = false;
        sh.status = 1;
        if (sh.flow == .normal) sh.flow = .discard;
        return 1;
    }
    if (!sh.opts.interactive) {
        sh.flow = .exit;
        sh.exit_status = 2;
    }
    sh.status = 2;
    return 2;
}

const OwnedAssign = struct { k: []u8, v: []u8 };

fn freeAssigns(allocator: std.mem.Allocator, assigns: []OwnedAssign) void {
    for (assigns) |a| {
        allocator.free(a.k);
        allocator.free(a.v);
    }
    allocator.free(assigns);
}

fn applyBashAssignment(sh: *Shell, a: ast.Assignment, err_out: *?[]u8) !enum { ok, var_err } {
    if (a.array) |items| {
        var arena = std.heap.ArenaAllocator.init(sh.allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        var values: std.ArrayList(Shell.ArrayInitItem) = .empty;
        for (items) |w| {
            if (try splitArrayKeyedItem(aa, w.parts)) |kv| {
                const key_word: ast.Word = .{ .parts = kv.key_parts, .span = w.span };
                const val_word: ast.Word = .{ .parts = kv.val_parts, .span = w.span };
                const key_raw = try expand.expandString(sh, aa, key_word, err_out);
                const key: []const u8 = if (sh.isAssoc(a.name)) key_raw else blk: {
                    const iv = arith.eval(sh, key_raw, err_out) catch |e| {
                        if (e == error.OutOfMemory) return error.OutOfMemory;
                        return error.ExpandFailed;
                    };
                    break :blk try std.fmt.allocPrint(aa, "{d}", .{iv});
                };
                const val = try expand.expandAssignmentString(sh, aa, val_word, err_out);
                try values.append(aa, .{ .key = key, .val = val });
                continue;
            }
            const expanded = try expand.expandWords(sh, aa, &.{w}, err_out);
            for (expanded) |f| try values.append(aa, .{ .key = null, .val = f });
        }
        sh.setArray(a.name, values.items, a.append) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return .var_err;
        };
        return .ok;
    }

    const val = try expand.expandAssignmentString(sh, sh.allocator, a.value, err_out);
    defer sh.allocator.free(val);

    if (a.index) |idx| {
        const text = try expand.expandString(sh, sh.allocator, idx, err_out);
        defer sh.allocator.free(text);
        var key_owned: ?[]u8 = null;
        defer if (key_owned) |ko| sh.allocator.free(ko);
        const key: []const u8 = if (sh.isAssoc(a.name)) text else blk: {
            const iv = arith.eval(sh, text, err_out) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return error.ExpandFailed;
            };
            key_owned = try std.fmt.allocPrint(sh.allocator, "{d}", .{iv});
            break :blk key_owned.?;
        };
        sh.setElement(a.name, key, val, a.append) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return .var_err;
        };
        return .ok;
    }

    var combined: ?[]u8 = null;
    defer if (combined) |c| sh.allocator.free(c);
    const eff_val: []const u8 = if (a.append and sh.isInteger(a.name)) blk: {
        const prev = sh.getVarSlice(a.name) orelse "0";
        const p = if (prev.len == 0) "0" else prev;
        combined = try std.fmt.allocPrint(sh.allocator, "({s})+({s})", .{ p, val });
        break :blk combined.?;
    } else if (a.append) blk: {
        const prev = sh.getVarSlice(a.name) orelse "";
        combined = try std.fmt.allocPrint(sh.allocator, "{s}{s}", .{ prev, val });
        break :blk combined.?;
    } else val;

    if (a.append and sh.isArray(a.name)) {
        sh.setElement(a.name, "0", eff_val, false) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return .var_err;
        };
        return .ok;
    }
    sh.setVar(a.name, eff_val) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .var_err;
    };
    return .ok;
}

fn traceCommand(sh: *const Shell, assigns: []const OwnedAssign, words: []const []const u8) void {
    if (!sh.opts.xtrace) return;
    const ps4 = sh.getVarSlice("PS4") orelse "+ ";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    out.appendSlice(sh.allocator, ps4) catch return;
    var first = true;
    for (assigns) |a| {
        if (!first) out.append(sh.allocator, ' ') catch return;
        first = false;
        out.appendSlice(sh.allocator, a.k) catch return;
        out.append(sh.allocator, '=') catch return;
        appendTraceQuoted(sh.allocator, &out, a.v) catch return;
    }
    for (words) |w| {
        if (!first) out.append(sh.allocator, ' ') catch return;
        first = false;
        appendTraceQuoted(sh.allocator, &out, w) catch return;
    }
    out.append(sh.allocator, '\n') catch return;
    sys.writeAll(2, out.items) catch {};
}

fn appendTraceQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var plain = s.len > 0;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./=:,+@%", c) == null) {
            plain = false;
            break;
        }
    }
    if (plain) {
        try out.appendSlice(allocator, s);
    } else {
        try out.append(allocator, '\'');
        for (s) |c| {
            if (c == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, c);
            }
        }
        try out.append(allocator, '\'');
    }
}

fn runSimple(sh: *Shell, sc: ast.SimpleCommand, in_child: bool) i32 {
    sh.cmdsub_status = null;
    if (sc.line > 0) {
        sh.lineno = sc.line;
        var lbuf: [32]u8 = undefined;
        const ls = std.fmt.bufPrint(&lbuf, "{d}", .{sc.line}) catch "1";
        sh.setVar("LINENO", ls) catch {};
    }

    var eerr: ?[]u8 = null;
    const words_owned = expand.expandWords(sh, sh.allocator, sc.words, &eerr) catch {
        return expansionFailed(sh, eerr);
    };
    defer {
        for (words_owned) |w| sh.allocator.free(w);
        sh.allocator.free(words_owned);
    }

    const words_const = sh.allocator.alloc([]const u8, words_owned.len) catch return 1;
    defer sh.allocator.free(words_const);
    for (words_owned, 0..) |w, i| words_const[i] = w;

    if (words_owned.len == 0) {
        var traced: std.ArrayList(OwnedAssign) = .empty;
        defer {
            for (traced.items) |a| {
                sh.allocator.free(a.k);
                sh.allocator.free(a.v);
            }
            traced.deinit(sh.allocator);
        }
        for (sc.assignments) |a| {
            if (a.index == null and a.array == null and !a.append) {
                var aerr: ?[]u8 = null;
                const val = expand.expandAssignmentString(sh, sh.allocator, a.value, &aerr) catch {
                    return expansionFailed(sh, aerr);
                };
                traced.append(sh.allocator, .{
                    .k = sh.allocator.dupe(u8, a.name) catch "",
                    .v = val,
                }) catch {
                    sh.allocator.free(val);
                    return 1;
                };
                sh.setVar(a.name, val) catch {
                    if (sh.takeLastVarError()) |m| {
                        defer sh.allocator.free(m);
                        sh.errMsg(m);
                    }
                    return specialFailure(sh, 1);
                };
            } else {
                var aerr: ?[]u8 = null;
                const res = applyBashAssignment(sh, a, &aerr) catch {
                    return expansionFailed(sh, aerr);
                };
                if (res == .var_err) {
                    if (sh.takeLastVarError()) |m| {
                        defer sh.allocator.free(m);
                        sh.errMsg(m);
                    }
                    return specialFailure(sh, 1);
                }
            }
        }
        traceCommand(sh, traced.items, words_const);
        var rerr: ?[]u8 = null;
        var saved = redirect.applyRedirects(sh, sc.redirects, &rerr) catch {
            if (rerr) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            checkErrexit(sh, 1);
            return 1;
        };
        saved.restore(sh.allocator);
        const st = sh.cmdsub_status orelse 0;
        checkErrexit(sh, st);
        return st;
    }

    // Expand prefix assignments.
    var assigns_list: std.ArrayList(OwnedAssign) = .empty;
    defer {
        for (assigns_list.items) |a| {
            sh.allocator.free(a.k);
            sh.allocator.free(a.v);
        }
        assigns_list.deinit(sh.allocator);
    }
    for (sc.assignments) |a| {
        if (a.index == null and a.array == null and !a.append) {
            var aerr: ?[]u8 = null;
            const val = expand.expandAssignmentString(sh, sh.allocator, a.value, &aerr) catch {
                return expansionFailed(sh, aerr);
            };
            assigns_list.append(sh.allocator, .{
                .k = sh.allocator.dupe(u8, a.name) catch "",
                .v = val,
            }) catch {
                sh.allocator.free(val);
                return 1;
            };
        } else {
            var aerr: ?[]u8 = null;
            const res = applyBashAssignment(sh, a, &aerr) catch {
                return expansionFailed(sh, aerr);
            };
            if (res == .var_err) {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
            }
        }
    }

    traceCommand(sh, assigns_list.items, words_const);

    const name = words_const[0];
    const builtin = sh.getBuiltin(name);

    // 1. Special builtin
    if (builtin != null and builtin.?.special) {
        for (assigns_list.items) |a| {
            sh.setVar(a.k, a.v) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
                return specialFailure(sh, 1);
            };
        }
        var rerr: ?[]u8 = null;
        var saved = redirect.applyRedirects(sh, sc.redirects, &rerr) catch {
            if (rerr) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            return specialFailure(sh, 1);
        };
        const was_ro = declReadonlySnapshot(sh, sc);
        defer sh.allocator.free(was_ro);
        const st = builtin.?.run(sh, words_const);
        applyDeclAssignments(sh, sc, was_ro, st == 0);
        if (std.mem.eql(u8, name, "exec") and (words_const.len == 1 or (words_const.len == 2 and std.mem.eql(u8, words_const[1], "--")))) {
            saved.forget(sh.allocator);
        } else {
            saved.restore(sh.allocator);
        }
        checkErrexit(sh, st);
        return st;
    }

    // 2. Shell function
    if (sh.functions.get(name)) |fh_ptr| {
        const fh = fh_ptr.retain();
        defer fh.release();
        var saved_vars = tempAssign(sh, assigns_list.items, true);
        var rerr: ?[]u8 = null;
        const st: i32 = if (redirect.applyRedirects(sh, sc.redirects, &rerr)) |s_fds| blk: {
            var sf = s_fds;
            const res = callFunction(sh, &fh.def, words_const[1..]);
            sf.restore(sh.allocator);
            break :blk res;
        } else |_| blk: {
            if (rerr) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            break :blk 1;
        };
        undoTempAssign(sh, &saved_vars);
        checkErrexit(sh, st);
        return st;
    }

    // 3. Regular builtin
    if (builtin) |b| {
        var saved_vars = tempAssign(sh, assigns_list.items, true);
        var rerr: ?[]u8 = null;
        const st: i32 = if (redirect.applyRedirects(sh, sc.redirects, &rerr)) |s_fds| blk: {
            var sf = s_fds;
            const was_ro = declReadonlySnapshot(sh, sc);
            defer sh.allocator.free(was_ro);
            const res = b.run(sh, words_const);
            applyDeclAssignments(sh, sc, was_ro, res == 0);
            sf.restore(sh.allocator);
            break :blk res;
        } else |_| blk: {
            if (rerr) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            break :blk 1;
        };
        undoTempAssign(sh, &saved_vars);
        checkErrexit(sh, st);
        return st;
    }

    // 4. autocd
    if (sh.opts.autocd and words_const.len == 1 and assigns_list.items.len == 0 and sc.redirects.len == 0) {
        const is_cmd = if (std.mem.indexOfScalar(u8, name, '/') != null)
            sys.isExecutable(sh.allocator, name)
        else blk: {
            const p = sh.findInPath(sh.allocator, name) catch null;
            if (p) |s| sh.allocator.free(s);
            break :blk p != null;
        };
        if (!is_cmd and sys.isDir(sh.allocator, name)) {
            if (sh.getBuiltin("cd")) |cd| {
                const cd_args = [_][]const u8{ "cd", "--", name };
                const st = cd.run(sh, &cd_args);
                checkErrexit(sh, st);
                return st;
            }
        }
    }

    // 5. External command
    const env_assigns = sh.allocator.alloc(Shell.EnvAssign, assigns_list.items.len) catch return 1;
    defer sh.allocator.free(env_assigns);
    for (assigns_list.items, 0..) |a, i| env_assigns[i] = .{ .k = a.k, .v = a.v };

    if (in_child) {
        execExternal(sh, words_const, env_assigns, sc.redirects);
    }
    var pgid: i32 = 0;
    const pid = jobs.spawn(sh, &pgid, true) catch {
        sh.errPrint("cannot fork: {s}", .{sys.strerrorSlice(sys.errnoCode())});
        return 2;
    };
    if (pid == 0) {
        sh.enterChild();
        execExternal(sh, words_const, env_assigns, sc.redirects);
    }
    const desc = std.mem.trim(u8, sh.current_line, " \t\r\n");
    const job = jobs.Job.init(sh.allocator, pgid, &.{pid}, desc) catch return 1;
    const st = jobs.waitForeground(sh, job);
    checkErrexit(sh, st);
    return st;
}

fn specialFailure(sh: *Shell, st: i32) i32 {
    if (!sh.opts.interactive) {
        sh.flow = .exit;
        sh.exit_status = st;
    }
    return st;
}

fn declReadonlySnapshot(sh: *const Shell, sc: ast.SimpleCommand) []bool {
    const out = sh.allocator.alloc(bool, sc.decl_assignments.len) catch return &.{};
    for (sc.decl_assignments, 0..) |a, i| {
        out[i] = if (sh.getVarPtr(a.name)) |v| v.readonly else false;
    }
    return out;
}

fn applyDeclAssignments(sh: *Shell, sc: ast.SimpleCommand, was_ro: []const bool, builtin_ok: bool) void {
    for (sc.decl_assignments, 0..) |a, i| {
        const prev_ro = if (i < was_ro.len) was_ro[i] else false;
        const now_ro = if (sh.getVarPtr(a.name)) |v| v.readonly else false;
        const newly_ro = builtin_ok and !prev_ro and now_ro;
        if (newly_ro) sh.clearReadonly(a.name);
        var err_msg: ?[]u8 = null;
        const res = applyBashAssignment(sh, a, &err_msg) catch {
            if (err_msg) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            if (newly_ro) sh.setReadonly(a.name) catch {};
            continue;
        };
        if (res == .var_err) {
            if (sh.takeLastVarError()) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
        }
        if (newly_ro) sh.setReadonly(a.name) catch {};
    }
}

fn tempAssign(sh: *Shell, assigns: []const OwnedAssign, export_it: bool) std.ArrayList(shell_mod.LocalSaved) {
    var saved: std.ArrayList(shell_mod.LocalSaved) = .empty;
    for (assigns) |a| {
        const snap = sh.varsSnapshot(a.k) catch null;
        const kdup = sh.allocator.dupe(u8, a.k) catch continue;
        saved.append(sh.allocator, .{ .name = kdup, .saved = snap }) catch {
            sh.allocator.free(kdup);
            if (snap) |s| {
                var mut_s = s;
                mut_s.deinit(sh.allocator);
            }
            continue;
        };
        sh.setVar(a.k, a.v) catch {
            if (sh.takeLastVarError()) |m| {
                defer sh.allocator.free(m);
                sh.errMsg(m);
            }
            continue;
        };
        if (export_it) sh.exportVar(a.k) catch {};
    }
    return saved;
}

fn undoTempAssign(sh: *Shell, saved: *std.ArrayList(shell_mod.LocalSaved)) void {
    var i = saved.items.len;
    while (i > 0) {
        i -= 1;
        const ls = saved.items[i];
        sh.restoreVar(ls.name, ls.saved) catch {};
        sh.allocator.free(ls.name);
    }
    saved.deinit(sh.allocator);
}

pub fn callFunction(sh: *Shell, f: *const ast.FunctionDef, args: []const []const u8) i32 {
    const saved_pos = sh.positional;
    sh.positional = .empty;
    for (args) |arg| {
        const dup = sh.allocator.dupe(u8, arg) catch continue;
        sh.positional.append(sh.allocator, dup) catch sh.allocator.free(dup);
    }

    sh.func_depth += 1;
    sh.local_frames.append(sh.allocator, .empty) catch {};
    var st = runCommand(sh, f.body, false);

    if (sh.local_frames.items.len > 0) {
        var frame = sh.local_frames.pop().?;
        var i = frame.items.len;
        while (i > 0) {
            i -= 1;
            const ls = frame.items[i];
            sh.restoreVar(ls.name, ls.saved) catch {};
            sh.allocator.free(ls.name);
        }
        frame.deinit(sh.allocator);
    }
    sh.func_depth -= 1;

    for (sh.positional.items) |p| sh.allocator.free(p);
    sh.positional.deinit(sh.allocator);
    sh.positional = saved_pos;

    if (sh.flow == .@"return") {
        sh.flow = .normal;
        st = sh.status;
    }
    sh.status = st;
    return st;
}

pub fn execExternal(sh: *Shell, words: []const []const u8, assigns: []const Shell.EnvAssign, redirects: []const ast.Redirect) noreturn {
    var rerr: ?[]u8 = null;
    _ = redirect.applyRedirects(sh, redirects, &rerr) catch {
        if (rerr) |m| {
            defer sh.allocator.free(m);
            sh.errMsg(m);
        }
        sys.exitNow(1);
    };
    const name = words[0];
    const path = (sh.findInPath(sh.allocator, name) catch null) orelse {
        sh.errPrint("{s}: not found", .{name});
        sys.exitNow(127);
    };
    defer sh.allocator.free(path);

    const env_owned = sh.buildEnvironment(sh.allocator, assigns) catch {
        sys.exitNow(126);
    };
    const env_const = sh.allocator.alloc([]const u8, env_owned.len) catch sys.exitNow(126);
    for (env_owned, 0..) |e, i| env_const[i] = e;

    const err_code = sys.execve(sh.allocator, path, words, env_const);
    if (err_code == @backingInt(std.posix.E.NOEXEC)) {
        const me = if (sh.exe_path.len > 0) sh.exe_path else "/bin/sh";
        var argv = sh.allocator.alloc([]const u8, words.len + 1) catch sys.exitNow(126);
        argv[0] = me;
        argv[1] = path;
        @memcpy(argv[2..], words[1..]);
        const err2 = sys.execve(sh.allocator, me, argv, env_const);
        sh.errPrint("{s}: {s}", .{ name, sys.strerrorSlice(err2) });
        sys.exitNow(126);
    }
    if (err_code == @backingInt(std.posix.E.NOENT)) {
        sh.errPrint("{s}: not found", .{name});
        sys.exitNow(127);
    }
    if (err_code == @backingInt(std.posix.E.ACCES) and sys.isDir(sh.allocator, path)) {
        sh.errPrint("{s}: Is a directory", .{name});
        sys.exitNow(126);
    }
    sh.errPrint("{s}: {s}", .{ name, sys.strerrorSlice(err_code) });
    sys.exitNow(126);
}

pub fn runCommandNoFunctions(sh: *Shell, words: []const []const u8) i32 {
    if (sh.getBuiltin(words[0])) |b| {
        return b.run(sh, words);
    }
    var pgid: i32 = 0;
    const pid = jobs.spawn(sh, &pgid, true) catch return 2;
    if (pid == 0) {
        sh.enterChild();
        execExternal(sh, words, &.{}, &.{});
    }
    const desc = std.mem.trim(u8, sh.current_line, " \t\r\n");
    const job = jobs.Job.init(sh.allocator, pgid, &.{pid}, desc) catch return 1;
    return jobs.waitForeground(sh, job);
}

const KeyedParts = struct { key_parts: []ast.WordPart, val_parts: []ast.WordPart };

fn splitArrayKeyedItem(arena: std.mem.Allocator, parts: []const ast.WordPart) !?KeyedParts {
    if (parts.len == 0 or parts[0] != .literal) return null;
    if (parts[0].literal.len == 0 or parts[0].literal[0] != '[') return null;

    var key_parts: std.ArrayList(ast.WordPart) = .empty;
    var depth: usize = 0;
    for (parts, 0..) |part, pi| {
        const start_in_part: usize = if (pi == 0) blk: {
            depth = 1;
            break :blk 1;
        } else 0;
        switch (part) {
            .literal => |s| {
                var i = start_in_part;
                while (i < s.len) : (i += 1) {
                    if (s[i] == '[') {
                        depth += 1;
                    } else if (s[i] == ']') {
                        depth -= 1;
                        if (depth == 0) {
                            if (i + 1 < s.len and s[i + 1] == '=') {
                                if (i > start_in_part) {
                                    try key_parts.append(arena, .{ .literal = s[start_in_part..i] });
                                }
                                var val_parts: std.ArrayList(ast.WordPart) = .empty;
                                if (i + 2 < s.len) {
                                    try val_parts.append(arena, .{ .literal = s[i + 2 ..] });
                                }
                                try val_parts.appendSlice(arena, parts[pi + 1 ..]);
                                return .{
                                    .key_parts = try key_parts.toOwnedSlice(arena),
                                    .val_parts = try val_parts.toOwnedSlice(arena),
                                };
                            }
                            return null;
                        }
                    }
                }
                if (start_in_part < s.len) {
                    try key_parts.append(arena, .{ .literal = s[start_in_part..] });
                }
            },
            else => try key_parts.append(arena, part),
        }
    }
    return null;
}

test "arith short circuit power and inc" {
    var sh = try Shell.init(std.testing.allocator);
    defer sh.deinit();
    var err_msg: ?[]u8 = null;
    try std.testing.expectEqual(@as(i64, 0), try arith.eval(&sh, "0 && 2 ** -1", &err_msg));
    try std.testing.expectError(error.ArithFailed, arith.eval(&sh, "2 ** -1", &err_msg));
    if (err_msg) |m| std.testing.allocator.free(m);
    err_msg = null;
    try sh.setVar("bad", "a b");
    try std.testing.expectEqual(@as(i64, 0), try arith.eval(&sh, "0 && ++bad", &err_msg));
}
