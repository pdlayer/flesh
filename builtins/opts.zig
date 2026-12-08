//! Option & alias builtins: `getopts`, `alias`, `unalias`, `shopt`.

const std = @import("std");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

fn finishGetopts(sh: *Shell, name: []const u8, optind: usize) i32 {
    sh.getopts_pos = 0;
    sh.setVar(name, "?") catch {};
    sh.unsetVar("OPTARG") catch {};
    var buf: [32]u8 = undefined;
    const oi = std.fmt.bufPrint(&buf, "{d}", .{optind}) catch "1";
    sh.setVar("OPTIND", oi) catch {};
    if (sh.getopts_optind.len > 0) sh.allocator.free(sh.getopts_optind);
    sh.getopts_optind = sh.allocator.dupe(u8, oi) catch &.{};
    return 1;
}

pub fn getopts(sh: *Shell, args: []const []const u8) i32 {
    const start: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 2 else 1;
    if (args.len < start + 2) return reg.usage(sh, "getopts", "usage: getopts optstring name [arg...]");
    const optstring = args[start];
    const name = args[start + 1];

    const use_explicit = args.len > start + 2;
    const param_count = if (use_explicit) args.len - (start + 2) else sh.positional.items.len;
    const getParam = struct {
        fn f(s: *const Shell, a: []const []const u8, st: usize, explicit: bool, idx: usize) ?[]const u8 {
            if (explicit) return if (st + 2 + idx < a.len) a[st + 2 + idx] else null;
            return if (idx < s.positional.items.len) s.positional.items[idx] else null;
        }
    }.f;
    _ = param_count;

    const silent = optstring.len > 0 and optstring[0] == ':';
    const opterr = !silent and !(if (sh.getVarSlice("OPTERR")) |v| std.mem.eql(u8, v, "0") else false);
    const spec = std.mem.trimStart(u8, optstring, ":");

    const optind_text = sh.getVarSlice("OPTIND") orelse "";
    if (!std.mem.eql(u8, optind_text, sh.getopts_optind)) {
        sh.getopts_pos = 0;
    }
    var optind: usize = @max(std.fmt.parseInt(usize, std.mem.trim(u8, optind_text, " \t"), 10) catch 1, 1);

    if (sh.getopts_pos == 0) {
        const arg = getParam(sh, args, start, use_explicit, optind - 1) orelse return finishGetopts(sh, name, optind);
        if (std.mem.eql(u8, arg, "--")) return finishGetopts(sh, name, optind + 1);
        if (arg.len <= 1 or arg[0] != '-') return finishGetopts(sh, name, optind);
        sh.getopts_pos = 1;
    }

    const raw_arg = getParam(sh, args, start, use_explicit, optind - 1) orelse return finishGetopts(sh, name, optind);
    if (sh.getopts_pos >= raw_arg.len) return finishGetopts(sh, name, optind);
    const c = raw_arg[sh.getopts_pos];
    sh.getopts_pos += 1;
    const at_end = sh.getopts_pos >= raw_arg.len;

    var res_buf: [1]u8 = .{c};
    var result: []const u8 = &res_buf;
    var optarg: ?[]const u8 = null;

    const spec_idx = if (c != ':') std.mem.indexOfScalar(u8, spec, c) else null;
    const known = spec_idx != null;
    const takes_arg = if (spec_idx) |si| (si + 1 < spec.len and spec[si + 1] == ':') else false;

    if (!known) {
        if (silent) {
            optarg = &res_buf;
        } else if (opterr) {
            sh.errPrint("getopts: illegal option -- {c}", .{c});
        }
        result = "?";
    } else if (takes_arg) {
        if (!at_end) {
            optarg = raw_arg[sh.getopts_pos..];
            sh.getopts_pos = raw_arg.len;
        } else if (getParam(sh, args, start, use_explicit, optind)) |next| {
            optarg = next;
            optind += 1;
        } else if (silent) {
            optarg = &res_buf;
            result = ":";
        } else {
            if (opterr) sh.errPrint("getopts: option requires an argument -- {c}", .{c});
            result = "?";
        }
    }

    if (sh.getopts_pos >= raw_arg.len) {
        optind += 1;
        sh.getopts_pos = 0;
    }

    sh.setVar(name, result) catch {};
    if (optarg) |v| {
        sh.setVar("OPTARG", v) catch {};
    } else {
        sh.unsetVar("OPTARG") catch {};
    }
    var buf: [32]u8 = undefined;
    const oi = std.fmt.bufPrint(&buf, "{d}", .{optind}) catch "1";
    sh.setVar("OPTIND", oi) catch {};
    if (sh.getopts_optind.len > 0) sh.allocator.free(sh.getopts_optind);
    sh.getopts_optind = sh.allocator.dupe(u8, oi) catch &.{};
    return 0;
}

pub fn alias(sh: *Shell, args: []const []const u8) i32 {
    if (args.len == 1) {
        const Pair = struct { k: []const u8, v: []const u8 };
        var list: std.ArrayList(Pair) = .empty;
        defer list.deinit(sh.allocator);
        var it = sh.aliases.iterator();
        while (it.next()) |kv| list.append(sh.allocator, .{ .k = kv.key_ptr.*, .v = kv.value_ptr.* }) catch {};
        std.mem.sort(Pair, list.items, {}, struct {
            fn lt(_: void, a: Pair, b: Pair) bool {
                return std.mem.order(u8, a.k, b.k) == .lt;
            }
        }.lt);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (list.items) |p| {
            const q = vars_cmd.shellQuote(sh.allocator, p.v) catch continue;
            defer sh.allocator.free(q);
            const line = std.fmt.allocPrint(sh.allocator, "{s}={s}\n", .{ p.k, q }) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    var st: i32 = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (args[1..]) |a| {
        if (std.mem.indexOfScalar(u8, a, '=')) |eq| {
            if (eq > 0) {
                sh.setAlias(a[0..eq], a[eq + 1 ..]) catch {};
                continue;
            }
        }
        if (sh.aliases.get(a)) |v| {
            const q = vars_cmd.shellQuote(sh.allocator, v) catch continue;
            defer sh.allocator.free(q);
            const line = std.fmt.allocPrint(sh.allocator, "{s}={s}\n", .{ a, q }) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
        } else {
            sh.errPrint("alias: {s}: not found", .{a});
            st = 1;
        }
    }
    _ = sh.writeOut(out.items);
    return st;
}

pub fn unalias(sh: *Shell, args: []const []const u8) i32 {
    if (args.len > 1 and std.mem.eql(u8, args[1], "-a")) {
        var it = sh.aliases.iterator();
        while (it.next()) |kv| {
            sh.allocator.free(kv.key_ptr.*);
            sh.allocator.free(kv.value_ptr.*);
        }
        sh.aliases.clearRetainingCapacity();
        return 0;
    }
    var st: i32 = 0;
    for (args[1..]) |a| {
        if (!sh.unsetAlias(a)) {
            sh.errPrint("unalias: {s}: not found", .{a});
            st = 1;
        }
    }
    return st;
}

pub fn shopt(sh: *Shell, args: []const []const u8) i32 {
    var print = false;
    var quiet = false;
    var set_flag = false;
    var unset_flag = false;
    var seto = false;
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
                'p' => print = true,
                'q' => quiet = true,
                's' => set_flag = true,
                'u' => unset_flag = true,
                'o' => seto = true,
                else => {
                    sh.errPrint("shopt: -{c}: invalid option\nshopt: usage: shopt [-pqsu] [-o] [optname ...]", .{c});
                    return 2;
                },
            }
        }
    }
    if (set_flag and unset_flag) {
        return reg.usage(sh, "shopt", "cannot set and unset shell options simultaneously");
    }
    const names = args[i..];

    if ((set_flag or unset_flag) and names.len > 0) {
        var st: i32 = 0;
        for (names) |n| {
            const ok = if (seto)
                (sh.opts.get(n) != null and sh.opts.set(n, set_flag))
            else
                (sh.opts.shoptSet(sh.allocator, n, set_flag) catch false);
            if (!ok) {
                sh.errPrint("shopt: {s}: invalid shell option name", .{n});
                st = 1;
            }
        }
        return st;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    var st: i32 = 0;

    if (names.len == 0) {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(sh.allocator);
        if (seto) {
            for (shell_mod.option_names) |spec| all.append(sh.allocator, spec.name) catch {};
        } else {
            for (shell_mod.shopt_names) |n| all.append(sh.allocator, n) catch {};
            for (shell_mod.shopt_compat) |c| all.append(sh.allocator, c.name) catch {};
            std.mem.sort([]const u8, all.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
        }
        for (all.items) |n| {
            const on = (if (seto) sh.opts.get(n) else sh.opts.shoptGet(n)) orelse false;
            if ((set_flag and !on) or (unset_flag and on)) continue;
            appendShoptLine(sh.allocator, &out, n, on, print, seto);
        }
    } else {
        for (names) |n| {
            const opt_on = if (seto) sh.opts.get(n) else sh.opts.shoptGet(n);
            if (opt_on) |on| {
                if (!on) st = 1;
                appendShoptLine(sh.allocator, &out, n, on, print, seto);
            } else {
                if (!quiet) sh.errPrint("shopt: {s}: invalid shell option name", .{n});
                st = 1;
            }
        }
    }
    if (!quiet) _ = sh.writeOut(out.items);
    return st;
}

fn appendShoptLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, on: bool, as_cmd: bool, seto: bool) void {
    const line = if (as_cmd)
        (if (seto)
            std.fmt.allocPrint(allocator, "set {c}o {s}\n", .{ @as(u8, if (on) '-' else '+'), name }) catch return
        else
            std.fmt.allocPrint(allocator, "shopt {s} {s}\n", .{ if (on) "-s" else "-u", name }) catch return)
    else
        std.fmt.allocPrint(allocator, "{s: <15}\t{s}\n", .{ name, if (on) "on" else "off" }) catch return;
    defer allocator.free(line);
    out.appendSlice(allocator, line) catch {};
}
