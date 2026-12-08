//! Control builtins: `:`, `true`, `false`, `break`, `continue`, `exit`,
//! `return`, `eval`, `.`, `source`, `exec`.

const std = @import("std");
const shell_mod = @import("../shell.zig");
const exec_mod = @import("../exec.zig");
const sys = @import("../sys.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

pub fn colon(_: *Shell, _: []const []const u8) i32 {
    return 0;
}

pub fn trueCmd(_: *Shell, _: []const []const u8) i32 {
    return 0;
}

pub fn falseCmd(_: *Shell, _: []const []const u8) i32 {
    return 1;
}

fn countArg(sh: *const Shell, args: []const []const u8) ?u32 {
    if (args.len < 2) return 1;
    const n = std.fmt.parseInt(u32, args[1], 10) catch {
        sh.errPrint("{s}: {s}: bad number", .{ args[0], args[1] });
        return null;
    };
    if (n < 1) {
        sh.errPrint("{s}: {s}: bad number", .{ args[0], args[1] });
        return null;
    }
    return n;
}

pub fn breakCmd(sh: *Shell, args: []const []const u8) i32 {
    const n = countArg(sh, args) orelse return 2;
    if (sh.loop_depth > 0) {
        sh.flow = .{ .@"break" = @min(n, sh.loop_depth) };
    }
    return 0;
}

pub fn continueCmd(sh: *Shell, args: []const []const u8) i32 {
    const n = countArg(sh, args) orelse return 2;
    if (sh.loop_depth > 0) {
        sh.flow = .{ .@"continue" = @min(n, sh.loop_depth) };
    }
    return 0;
}

fn statusArg(sh: *const Shell, args: []const []const u8) struct { ok: bool, st: i32 } {
    if (args.len < 2) return .{ .ok = true, .st = sh.status };
    const n = std.fmt.parseInt(i64, args[1], 10) catch {
        sh.errPrint("{s}: {s}: bad number", .{ args[0], args[1] });
        return .{ .ok = false, .st = 2 };
    };
    return .{ .ok = true, .st = @intCast(n & 0xff) };
}

pub fn exit(sh: *Shell, args: []const []const u8) i32 {
    const res = statusArg(sh, args);
    sh.flow = .exit;
    sh.exit_status = res.st;
    return res.st;
}

pub fn returnCmd(sh: *Shell, args: []const []const u8) i32 {
    const res = statusArg(sh, args);
    if (!res.ok) return res.st;
    if (sh.func_depth == 0 and sh.source_depth == 0) {
        sh.errMsg("return: can only be used in a function or sourced script");
        return 1;
    }
    sh.flow = .@"return";
    return res.st;
}

pub fn eval(sh: *Shell, args: []const []const u8) i32 {
    const start: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 2 else 1;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sh.allocator);
    for (args[start..], 0..) |a, i| {
        if (i > 0) buf.append(sh.allocator, ' ') catch return 1;
        buf.appendSlice(sh.allocator, a) catch return 1;
    }
    return sh.runSource(buf.items);
}

pub fn dot(sh: *Shell, args: []const []const u8) i32 {
    const cmd = args[0];
    const start: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 2 else 1;
    if (start >= args.len) return reg.usage(sh, cmd, "filename argument required");
    const name = args[start];

    const path: ?[]u8 = if (std.mem.indexOfScalar(u8, name, '/') != null)
        sh.allocator.dupe(u8, name) catch return 1
    else blk: {
        const p = sh.getVarSlice("PATH") orelse "";
        var it = std.mem.splitScalar(u8, p, ':');
        while (it.next()) |dir_raw| {
            const dir = if (dir_raw.len == 0) "." else dir_raw;
            const full = std.fmt.allocPrint(sh.allocator, "{s}/{s}", .{ dir, name }) catch return 1;
            if (sys.isFile(sh.allocator, full)) break :blk full;
            sh.allocator.free(full);
        }
        if (std.mem.eql(u8, cmd, "source") and sys.isFile(sh.allocator, name)) {
            break :blk sh.allocator.dupe(u8, name) catch return 1;
        }
        break :blk null;
    };
    const file_path = path orelse {
        sh.errPrint("{s}: {s}: not found", .{ cmd, name });
        return 1;
    };
    defer sh.allocator.free(file_path);

    const fd = sys.openPath(sh.allocator, file_path, .{ .ACCMODE = .RDONLY }) catch {
        sh.errPrint("{s}: {s}: {s}", .{ cmd, file_path, sys.strerrorSlice(sys.errnoCode()) });
        return 1;
    };
    const src = blk: {
        defer sys.close(fd);
        break :blk sys.readToEnd(sh.allocator, fd) catch {
            sh.errPrint("{s}: {s}: read failed", .{ cmd, file_path });
            return 1;
        };
    };
    defer sh.allocator.free(src);

    const extra_start = start + 1;
    var saved_pos: ?std.ArrayList([]u8) = null;
    if (args.len > extra_start) {
        saved_pos = sh.positional;
        sh.positional = .empty;
        for (args[extra_start..]) |a| {
            const dup = sh.allocator.dupe(u8, a) catch continue;
            sh.positional.append(sh.allocator, dup) catch sh.allocator.free(dup);
        }
    }

    sh.source_depth += 1;
    var saved_source: ?shell_mod.Var = null;
    var had_saved_source = false;
    if (sh.opts.arrays) {
        had_saved_source = true;
        saved_source = sh.varsSnapshot("BASH_SOURCE") catch null;
        const item = [_]Shell.ArrayInitItem{.{ .key = null, .val = file_path }};
        sh.setArray("BASH_SOURCE", &item, false) catch {};
    }

    const st = sh.runSource(src);

    if (had_saved_source) {
        sh.restoreVar("BASH_SOURCE", saved_source) catch {};
    }
    sh.source_depth -= 1;
    if (saved_pos) |sp| {
        for (sh.positional.items) |p| sh.allocator.free(p);
        sh.positional.deinit(sh.allocator);
        sh.positional = sp;
    }
    if (sh.flow == .@"return") sh.flow = .normal;
    return st;
}

pub fn exec(sh: *Shell, args: []const []const u8) i32 {
    const rest = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) args[2..] else args[1..];
    if (rest.len == 0) return 0;
    exec_mod.execExternal(sh, rest, &.{}, &.{});
}
