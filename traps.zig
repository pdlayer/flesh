//! `trap`: commands run when a signal arrives or the shell exits.

const std = @import("std");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const Shell = shell_mod.Shell;

/// Pseudo-signal number for `trap ... ERR` (bash).
pub const trap_err: i32 = -1;

pub fn setTrap(sh: *Shell, sig: i32, action: ?[]const u8) !void {
    sh.clearSubshellTraps();
    if (action) |a| {
        if (sig > 0) {
            if (a.len == 0) {
                sys.ignoreSignal(sig);
            } else {
                sys.catchSignal(sig);
            }
        }
        const dup = try sh.allocator.dupe(u8, a);
        const gop = try sh.traps.getOrPut(sh.allocator, sig);
        if (gop.found_existing) sh.allocator.free(gop.value_ptr.*);
        gop.value_ptr.* = dup;
    } else {
        if (sh.traps.fetchRemove(sig)) |kv| {
            sh.allocator.free(kv.value);
        }
        if (sig > 0) defaultDisposition(sh, sig);
    }
}

fn defaultDisposition(sh: *const Shell, sig: i32) void {
    const interactive = sh.opts.interactive and !sh.in_subshell;
    if (sig == @backingInt(std.c.SIG.INT) and interactive) {
        sys.catchSignal(sig);
    } else if ((sig == @backingInt(std.c.SIG.QUIT) or sig == @backingInt(std.c.SIG.TERM)) and interactive) {
        sys.ignoreSignal(sig);
    } else if ((sig == @backingInt(std.c.SIG.TSTP) or sig == @backingInt(std.c.SIG.TTIN) or sig == @backingInt(std.c.SIG.TTOU)) and sh.jobControl()) {
        sys.ignoreSignal(sig);
    } else {
        sys.defaultSignal(sig);
    }
}

pub fn hasTrap(sh: *const Shell, sig: i32) bool {
    const a = sh.traps.get(sig) orelse return false;
    return a.len > 0;
}

pub const TrapEntry = struct { sig: i32, action: []u8 };

pub fn trapsSorted(sh: *const Shell, allocator: std.mem.Allocator) ![]TrapEntry {
    const map = if (sh.subshell_traps) |*st| st else &sh.traps;
    var list: std.ArrayList(TrapEntry) = .empty;
    errdefer {
        for (list.items) |it| allocator.free(it.action);
        list.deinit(allocator);
    }
    var it = map.iterator();
    while (it.next()) |kv| {
        try list.append(allocator, .{
            .sig = kv.key_ptr.*,
            .action = try allocator.dupe(u8, kv.value_ptr.*),
        });
    }
    std.mem.sort(TrapEntry, list.items, {}, struct {
        fn lessThan(_: void, a: TrapEntry, b: TrapEntry) bool {
            return a.sig < b.sig;
        }
    }.lessThan);
    return try list.toOwnedSlice(allocator);
}

pub fn runPendingTraps(sh: *Shell) void {
    if (sh.in_trap) return;
    const pending = sys.takePending(sh.allocator) catch return;
    defer sh.allocator.free(pending);
    for (pending) |sig| {
        const act_slice = sh.traps.get(sig) orelse continue;
        if (act_slice.len == 0) continue;
        const action = sh.allocator.dupe(u8, act_slice) catch continue;
        defer sh.allocator.free(action);
        sh.in_trap = true;
        const saved_status = sh.status;
        _ = sh.runSource(action);
        if (sh.flow != .exit) {
            sh.status = saved_status;
        }
        sh.in_trap = false;
    }
}

pub fn runExitTrap(sh: *Shell) void {
    const kv = sh.traps.fetchRemove(0) orelse return;
    defer sh.allocator.free(kv.value);
    if (kv.value.len == 0) return;
    const st = sh.finalStatus();
    sh.flow = .normal;
    sh.in_trap = true;
    sh.status = st;
    _ = sh.runSource(kv.value);
    sh.in_trap = false;
    if (sh.flow != .exit) {
        sh.flow = .exit;
        sh.exit_status = st;
    }
}

pub fn runErrTrap(sh: *Shell, st: i32) void {
    if (sh.in_err_trap) return;
    const act_slice = sh.traps.get(trap_err) orelse return;
    if (act_slice.len == 0) return;
    const action = sh.allocator.dupe(u8, act_slice) catch return;
    defer sh.allocator.free(action);
    sh.in_err_trap = true;
    sh.status = st;
    _ = sh.runSource(action);
    sh.in_err_trap = false;
    if (sh.flow != .exit) {
        sh.status = st;
    }
}

pub fn resetTrapsForChild(sh: *Shell) void {
    sh.clearSubshellTraps();
    var snap: std.AutoHashMapUnmanaged(i32, []u8) = .empty;
    var it = sh.traps.iterator();
    while (it.next()) |kv| {
        const dup = sh.allocator.dupe(u8, kv.value_ptr.*) catch continue;
        snap.put(sh.allocator, kv.key_ptr.*, dup) catch sh.allocator.free(dup);
    }
    sh.subshell_traps = snap;

    const keep_err = sh.opts.errtrace;
    var to_remove: std.ArrayList(i32) = .empty;
    defer to_remove.deinit(sh.allocator);
    var it2 = sh.traps.iterator();
    while (it2.next()) |kv| {
        const s = kv.key_ptr.*;
        if (kv.value_ptr.*.len > 0 and !(keep_err and s == trap_err)) {
            to_remove.append(sh.allocator, s) catch {};
        }
    }
    for (to_remove.items) |sig| {
        if (sh.traps.fetchRemove(sig)) |kv| {
            sh.allocator.free(kv.value);
        }
        if (sig > 0) sys.defaultSignal(sig);
    }
}
