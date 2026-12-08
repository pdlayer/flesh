//! Variable & parameter builtins: `export`, `readonly`, `unset`, `shift`, `set`.

const std = @import("std");
const ast = @import("../ast.zig");
const arith = @import("../arith.zig");
const shell_mod = @import("../shell.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

pub fn shellQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return try out.toOwnedSlice(allocator);
}

fn assignArgs(sh: *Shell, args: []const []const u8, is_export: bool) i32 {
    const prefix: []const u8 = if (is_export) "export" else "readonly";
    var i: usize = 1;
    var unexport = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-p")) continue;
        if (is_export and std.mem.eql(u8, a, "-n")) {
            unexport = true;
            continue;
        }
        break;
    }
    const rest = args[i..];
    if (rest.len == 0) {
        const sorted = sh.varsSorted(sh.allocator) catch return 1;
        defer sh.allocator.free(sorted);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (sorted) |vp| {
            const match = if (is_export) vp.@"var".exported else vp.@"var".readonly;
            if (!match) continue;
            if (vp.@"var".value) |val| {
                const q = shellQuote(sh.allocator, val) catch continue;
                defer sh.allocator.free(q);
                const line = std.fmt.allocPrint(sh.allocator, "{s} {s}={s}\n", .{ prefix, vp.name, q }) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
            } else {
                const line = std.fmt.allocPrint(sh.allocator, "{s} {s}\n", .{ prefix, vp.name }) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
            }
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    var st: i32 = 0;
    for (rest) |a| {
        const eq = std.mem.indexOfScalar(u8, a, '=');
        const name = if (eq) |e| a[0..e] else a;
        const val: ?[]const u8 = if (eq) |e| a[e + 1 ..] else null;
        if (!ast.isName(name)) {
            sh.errPrint("{s}: {s}: bad variable name", .{ args[0], name });
            st = 1;
            continue;
        }
        if (val) |v| {
            sh.setVar(name, v) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
                st = 1;
                continue;
            };
        }
        if (unexport) {
            sh.unexportVar(name);
        } else if (is_export) {
            sh.exportVar(name) catch {};
        } else {
            sh.setReadonly(name) catch {};
        }
    }
    return st;
}

pub fn exportCmd(sh: *Shell, args: []const []const u8) i32 {
    return assignArgs(sh, args, true);
}

pub fn readonly(sh: *Shell, args: []const []const u8) i32 {
    return assignArgs(sh, args, false);
}

pub fn unset(sh: *Shell, args: []const []const u8) i32 {
    var functions = false;
    var refs = false;
    var st: i32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-f")) {
            functions = true;
        } else if (std.mem.eql(u8, a, "-v")) {
            functions = false;
        } else if (std.mem.eql(u8, a, "-n")) {
            refs = true;
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else break;
    }
    for (args[i..]) |n| {
        if (functions) {
            sh.unsetFunction(n);
            continue;
        }
        if (refs) {
            sh.unsetRef(n) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("unset: {s}", .{m});
                }
                st = 1;
            };
            continue;
        }
        if (std.mem.indexOfScalar(u8, n, '[')) |lb| {
            if (n[n.len - 1] == ']' and sh.isArray(n[0..lb])) {
                const name = n[0..lb];
                const raw_key = n[lb + 1 .. n.len - 1];
                if (std.mem.eql(u8, raw_key, "@") or std.mem.eql(u8, raw_key, "*")) {
                    sh.unsetVar(name) catch {};
                    continue;
                }
                if (sh.isAssoc(name)) {
                    sh.unsetElement(name, raw_key);
                } else {
                    var aerr: ?[]u8 = null;
                    const iv = arith.eval(sh, raw_key, &aerr) catch {
                        if (aerr) |m| {
                            defer sh.allocator.free(m);
                            sh.errPrint("unset: {s}: {s}", .{ n, m });
                        }
                        st = 1;
                        continue;
                    };
                    var kbuf: [32]u8 = undefined;
                    const ks = std.fmt.bufPrint(&kbuf, "{d}", .{iv}) catch continue;
                    sh.unsetElement(name, ks);
                }
                continue;
            }
        }
        if (!ast.isName(n)) {
            sh.errPrint("unset: {s}: bad variable name", .{n});
            st = 1;
        } else {
            sh.unsetScoped(n) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("unset: {s}", .{m});
                }
                st = 1;
            };
        }
    }
    return st;
}

pub fn shift(sh: *Shell, args: []const []const u8) i32 {
    const n: usize = if (args.len < 2) 1 else (std.fmt.parseInt(usize, args[1], 10) catch {
        sh.errPrint("shift: {s}: bad number", .{args[1]});
        return 2;
    });
    if (n > sh.positional.items.len) {
        sh.errMsg("shift: can't shift that many");
        return 1;
    }
    for (sh.positional.items[0..n]) |p| sh.allocator.free(p);
    std.mem.copyForwards([]u8, sh.positional.items[0 .. sh.positional.items.len - n], sh.positional.items[n..]);
    sh.positional.shrinkRetainingCapacity(sh.positional.items.len - n);
    return 0;
}

pub fn set(sh: *Shell, args: []const []const u8) i32 {
    if (args.len == 1) {
        const sorted = sh.varsSorted(sh.allocator) catch return 1;
        defer sh.allocator.free(sorted);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (sorted) |vp| {
            if (vp.@"var".value) |val| {
                const q = shellQuote(sh.allocator, val) catch continue;
                defer sh.allocator.free(q);
                const line = std.fmt.allocPrint(sh.allocator, "{s}={s}\n", .{ vp.name, q }) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
            }
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    var i: usize = 1;
    var new_pos: ?[]const []const u8 = null;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            new_pos = args[i + 1 ..];
            break;
        }
        if (a.len == 0 or (a[0] != '-' and a[0] != '+')) {
            new_pos = args[i..];
            break;
        }
        const on = a[0] == '-';
        const body = a[1..];
        if (body.len == 0) {
            if (on) {
                sh.opts.xtrace = false;
                sh.opts.verbose = false;
                if (i + 1 < args.len) new_pos = args[i + 1 ..];
                break;
            }
            continue;
        }
        for (body) |c| {
            if (c == 'o') {
                i += 1;
                if (i >= args.len) {
                    printOptions(sh, on);
                    return 0;
                }
                if (!sh.opts.set(args[i], on)) {
                    return specialError(sh, "set: {s}: unknown option", .{args[i]});
                }
            } else if (shell_mod.Options.nameOfFlag(c)) |name| {
                _ = sh.opts.set(name, on);
            } else {
                return specialError(sh, "set: -{c}: unknown option", .{c});
            }
        }
    }

    if (new_pos) |np| {
        for (sh.positional.items) |p| sh.allocator.free(p);
        sh.positional.clearRetainingCapacity();
        for (np) |item| {
            const dup = sh.allocator.dupe(u8, item) catch continue;
            sh.positional.append(sh.allocator, dup) catch sh.allocator.free(dup);
        }
    }
    return 0;
}

fn specialError(sh: *Shell, comptime fmt: []const u8, args: anytype) i32 {
    sh.errPrint(fmt, args);
    if (!sh.opts.interactive) {
        sh.flow = .exit;
        sh.exit_status = 2;
    }
    return 2;
}

fn printOptions(sh: *const Shell, human: bool) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (shell_mod.option_names) |spec| {
        const on = sh.opts.get(spec.name) orelse false;
        const line = if (human)
            std.fmt.allocPrint(sh.allocator, "{s: <12}{s}\n", .{ spec.name, if (on) "on" else "off" }) catch continue
        else
            std.fmt.allocPrint(sh.allocator, "set {c}o {s}\n", .{ @as(u8, if (on) '-' else '+'), spec.name }) catch continue;
        defer sh.allocator.free(line);
        out.appendSlice(sh.allocator, line) catch {};
    }
    _ = sh.writeOut(out.items);
}
