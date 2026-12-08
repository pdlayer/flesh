//! `trap` builtin.

const std = @import("std");
const sys = @import("../sys.zig");
const traps = @import("../traps.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const Shell = shell_mod.Shell;

fn nameOf(allocator: std.mem.Allocator, sig: i32) ![]u8 {
    if (sig == 0) return try allocator.dupe(u8, "EXIT");
    if (sig == traps.trap_err) return try allocator.dupe(u8, "ERR");
    if (try sys.signalName(allocator, sig)) |n| return n;
    return try std.fmt.allocPrint(allocator, "{d}", .{sig});
}

fn parseSig(s: []const u8) ?i32 {
    if (std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "EXIT")) return 0;
    if (std.ascii.eqlIgnoreCase(s, "ERR")) return traps.trap_err;
    const n = sys.signalNumber(s) orelse return null;
    return if (n > 0) n else null;
}

pub fn trap(sh: *Shell, args: []const []const u8) i32 {
    var rest = args[1..];
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];

    if (rest.len == 0 or std.mem.eql(u8, rest[0], "-p")) {
        var filter = if (rest.len > 0 and std.mem.eql(u8, rest[0], "-p")) rest[1..] else rest[0..0];
        if (filter.len > 0 and std.mem.eql(u8, filter[0], "--")) filter = filter[1..];
        const sorted = traps.trapsSorted(sh, sh.allocator) catch return 1;
        defer {
            for (sorted) |e| sh.allocator.free(e.action);
            sh.allocator.free(sorted);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        if (filter.len == 0) {
            for (sorted) |e| {
                const q = vars_cmd.shellQuote(sh.allocator, e.action) catch continue;
                defer sh.allocator.free(q);
                const nm = nameOf(sh.allocator, e.sig) catch continue;
                defer sh.allocator.free(nm);
                const line = std.fmt.allocPrint(sh.allocator, "trap -- {s} {s}\n", .{ q, nm }) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
            }
            _ = sh.writeOut(out.items);
            return 0;
        }
        var st: i32 = 0;
        for (filter) |s| {
            const n = parseSig(s) orelse {
                sh.errPrint("trap: {s}: bad trap", .{s});
                st = 1;
                continue;
            };
            for (sorted) |e| {
                if (e.sig == n) {
                    const q = vars_cmd.shellQuote(sh.allocator, e.action) catch continue;
                    defer sh.allocator.free(q);
                    const nm = nameOf(sh.allocator, n) catch continue;
                    defer sh.allocator.free(nm);
                    const line = std.fmt.allocPrint(sh.allocator, "trap -- {s} {s}\n", .{ q, nm }) catch continue;
                    defer sh.allocator.free(line);
                    out.appendSlice(sh.allocator, line) catch {};
                    break;
                }
            }
        }
        _ = sh.writeOut(out.items);
        return st;
    }

    if (std.mem.eql(u8, rest[0], "-l")) {
        const all = sys.allSignals(sh.allocator) catch return 1;
        defer {
            for (all) |s| sh.allocator.free(s.name);
            sh.allocator.free(all);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (all) |s| {
            const line = std.fmt.allocPrint(sh.allocator, "{d}) {s}\n", .{ s.num, s.name }) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    const first_is_num = (std.fmt.parseInt(u32, rest[0], 10) catch null) != null;
    const reset_only = first_is_num or (rest.len == 1 and parseSig(rest[0]) != null);
    const action: ?[]const u8 = if (reset_only or std.mem.eql(u8, rest[0], "-")) null else rest[0];
    const sigs = if (reset_only) rest else rest[1..];

    var st: i32 = 0;
    for (sigs) |s| {
        const n = parseSig(s) orelse {
            sh.errPrint("trap: {s}: bad trap", .{s});
            st = 1;
            continue;
        };
        if (n == @backingInt(std.c.SIG.KILL) or n == @backingInt(std.c.SIG.STOP)) {
            sh.errPrint("trap: {s}: cannot be trapped", .{s});
            st = 1;
            continue;
        }
        traps.setTrap(sh, n, action) catch {};
    }
    if (st != 0 and !sh.opts.interactive) {
        sh.flow = .exit;
        sh.exit_status = st;
    }
    return st;
}
