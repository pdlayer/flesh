//! Bash `declare` / `typeset` and `local`.

const std = @import("std");
const ast = @import("../ast.zig");
const shell_mod = @import("../shell.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

fn dquote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (s) |c| {
        if (c == '\\' or c == '"' or c == '$' or c == '`') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    try out.append(allocator, '"');
    return try out.toOwnedSlice(allocator);
}

fn describe(sh: *const Shell, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const v = sh.varRaw(name) orelse return null;
    var fbuf: [16]u8 = undefined;
    var flen: usize = 0;
    if (v.array) |a| {
        fbuf[flen] = if (a == .indexed) 'a' else 'A';
        flen += 1;
    }
    if (v.integer) {
        fbuf[flen] = 'i';
        flen += 1;
    }
    if (v.lower) {
        fbuf[flen] = 'l';
        flen += 1;
    }
    if (v.nameref) {
        fbuf[flen] = 'n';
        flen += 1;
    }
    if (v.readonly) {
        fbuf[flen] = 'r';
        flen += 1;
    }
    if (v.upper) {
        fbuf[flen] = 'u';
        flen += 1;
    }
    if (v.exported) {
        fbuf[flen] = 'x';
        flen += 1;
    }

    var flag_str_buf: [20]u8 = undefined;
    const flags: []const u8 = if (flen == 0) "--" else blk: {
        flag_str_buf[0] = '-';
        @memcpy(flag_str_buf[1 .. 1 + flen], fbuf[0..flen]);
        break :blk flag_str_buf[0 .. 1 + flen];
    };

    if (v.array) |*arr| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        switch (arr.*) {
            .indexed => |m| {
                var entries: std.ArrayList(shell_mod.IndexedEntry) = .empty;
                defer entries.deinit(allocator);
                var it = m.iterator();
                while (it.next()) |kv| try entries.append(allocator, .{ .key = kv.key_ptr.*, .val = kv.value_ptr.* });
                std.mem.sort(shell_mod.IndexedEntry, entries.items, {}, struct {
                    fn lt(_: void, a: shell_mod.IndexedEntry, b: shell_mod.IndexedEntry) bool {
                        return a.key < b.key;
                    }
                }.lt);
                for (entries.items, 0..) |e, idx| {
                    if (idx > 0) try body.append(allocator, ' ');
                    const qv = try dquote(allocator, e.val);
                    defer allocator.free(qv);
                    const part = try std.fmt.allocPrint(allocator, "[{d}]={s}", .{ e.key, qv });
                    defer allocator.free(part);
                    try body.appendSlice(allocator, part);
                }
            },
            .assoc => |m| {
                var entries: std.ArrayList(shell_mod.AssocEntry) = .empty;
                defer entries.deinit(allocator);
                var it = m.iterator();
                while (it.next()) |kv| try entries.append(allocator, .{ .key = @constCast(kv.key_ptr.*), .val = kv.value_ptr.* });
                std.mem.sort(shell_mod.AssocEntry, entries.items, {}, struct {
                    fn lt(_: void, a: shell_mod.AssocEntry, b: shell_mod.AssocEntry) bool {
                        return std.mem.order(u8, a.key, b.key) == .lt;
                    }
                }.lt);
                for (entries.items, 0..) |e, idx| {
                    if (idx > 0) try body.append(allocator, ' ');
                    const qk = try dquote(allocator, e.key);
                    defer allocator.free(qk);
                    const qv = try dquote(allocator, e.val);
                    defer allocator.free(qv);
                    const part = try std.fmt.allocPrint(allocator, "[{s}]={s}", .{ qk, qv });
                    defer allocator.free(part);
                    try body.appendSlice(allocator, part);
                }
            },
        }
        return try std.fmt.allocPrint(allocator, "declare {s} {s}=({s})", .{ flags, name, body.items });
    }
    if (v.value) |val| {
        const qv = try dquote(allocator, val);
        defer allocator.free(qv);
        return try std.fmt.allocPrint(allocator, "declare {s} {s}={s}", .{ flags, name, qv });
    }
    return try std.fmt.allocPrint(allocator, "declare {s} {s}", .{ flags, name });
}

fn run(sh: *Shell, args: []const []const u8, force_local: bool) i32 {
    const cmd = args[0];
    var indexed = false;
    var assoc = false;
    var readonly = false;
    var global = false;
    var print = false;
    var funcs = false;
    var func_names_only = false;
    var export_opt: ?bool = null;
    var attr_i: ?bool = null;
    var attr_l: ?bool = null;
    var attr_u: ?bool = null;
    var attr_n: ?bool = null;

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.allocator);
    var options_done = false;

    for (args[1..]) |a| {
        if (!options_done and std.mem.eql(u8, a, "--")) {
            options_done = true;
            continue;
        }
        if (!options_done and a.len > 1 and (a[0] == '-' or a[0] == '+')) {
            const on = a[0] == '-';
            for (a[1..]) |c| {
                switch (c) {
                    'a' => {
                        if (!on) return reg.usage(sh, cmd, "+a: cannot destroy array variables this way");
                        indexed = true;
                    },
                    'A' => {
                        if (!on) return reg.usage(sh, cmd, "+A: cannot destroy array variables this way");
                        assoc = true;
                    },
                    'r' => {
                        if (!on) return reg.usage(sh, cmd, "+r: cannot remove readonly attribute");
                        readonly = true;
                    },
                    'x' => export_opt = on,
                    'g' => global = true,
                    'p' => print = true,
                    'f' => funcs = true,
                    'F' => {
                        funcs = true;
                        func_names_only = true;
                    },
                    'i' => attr_i = on,
                    'l' => {
                        attr_l = on;
                        if (on) attr_u = null;
                    },
                    'u' => {
                        attr_u = on;
                        if (on) attr_l = null;
                    },
                    'n' => attr_n = on,
                    't' => {},
                    else => {
                        sh.errPrint("{s}: -{c}: invalid option", .{ cmd, c });
                        return 2;
                    },
                }
            }
            continue;
        }
        options_done = true;
        names.append(sh.allocator, a) catch return 1;
    }

    if (assoc and !sh.opts.assoc and !sh.opts.arrays) {
        return reg.usage(sh, cmd, "-A needs `set -o assoc` (or `set -o bash`)");
    }

    if (funcs) {
        var defined: std.ArrayList([]const u8) = .empty;
        defer defined.deinit(sh.allocator);
        var fit = sh.functions.keyIterator();
        while (fit.next()) |k| defined.append(sh.allocator, k.*) catch {};
        std.mem.sort([]const u8, defined.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        var st: i32 = 0;
        for (names.items) |n| {
            if (!sh.functions.contains(n)) st = 1;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (defined.items) |f| {
            var wanted = names.items.len == 0;
            if (!wanted) {
                for (names.items) |n| {
                    if (std.mem.eql(u8, n, f)) {
                        wanted = true;
                        break;
                    }
                }
            }
            if (!wanted) continue;
            if (func_names_only) {
                const line = if (names.items.len == 0)
                    std.fmt.allocPrint(sh.allocator, "declare -f {s}\n", .{f}) catch continue
                else
                    std.fmt.allocPrint(sh.allocator, "{s}\n", .{f}) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
            } else if (sh.functions.get(f)) |fh| {
                out.appendSlice(sh.allocator, fh.def.source) catch {};
                out.append(sh.allocator, '\n') catch {};
            }
        }
        _ = sh.writeOut(out.items);
        return st;
    }

    if (print or names.items.len == 0) {
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(sh.allocator);
        if (names.items.len == 0) {
            if (force_local and sh.local_frames.items.len > 0) {
                const frame = &sh.local_frames.items[sh.local_frames.items.len - 1];
                for (frame.items) |ls| {
                    if (sh.varRaw(ls.name)) |v| {
                        if (matchesFilter(v, indexed, assoc, readonly, export_opt, attr_i, attr_l, attr_u, attr_n)) {
                            list.append(sh.allocator, ls.name) catch {};
                        }
                    }
                }
                std.mem.sort([]const u8, list.items, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);
            } else {
                const sorted = sh.varsSorted(sh.allocator) catch return 1;
                defer sh.allocator.free(sorted);
                for (sorted) |vp| {
                    if (matchesFilter(vp.@"var", indexed, assoc, readonly, export_opt, attr_i, attr_l, attr_u, attr_n)) {
                        list.append(sh.allocator, vp.name) catch {};
                    }
                }
            }
        } else {
            for (names.items) |n| list.append(sh.allocator, n) catch {};
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        var st: i32 = 0;
        for (list.items) |n| {
            const line = (describe(sh, sh.allocator, n) catch null) orelse {
                sh.errPrint("{s}: {s}: not found", .{ cmd, n });
                st = 1;
                continue;
            };
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
            out.append(sh.allocator, '\n') catch {};
        }
        _ = sh.writeOut(out.items);
        return st;
    }

    const make_local = force_local or (sh.inFunction() and !global);
    var st: i32 = 0;
    for (names.items) |spec| {
        var name: []const u8 = spec;
        var append = false;
        var val: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, spec, '=')) |eq| {
            const lhs = spec[0..eq];
            val = spec[eq + 1 ..];
            if (lhs.len > 0 and lhs[lhs.len - 1] == '+') {
                name = lhs[0 .. lhs.len - 1];
                append = true;
            } else {
                name = lhs;
            }
        }
        if (!ast.isName(name)) {
            sh.errPrint("{s}: `{s}': not a valid identifier", .{ cmd, spec });
            st = 1;
            continue;
        }
        if (make_local) {
            sh.makeLocal(name) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errMsg(m);
                }
                return 1;
            };
        }
        if (indexed or assoc) {
            sh.declareArray(name, assoc) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("{s}: {s}", .{ cmd, m });
                }
                st = 1;
                continue;
            };
        }
        if (attr_n) |on| {
            sh.setNameref(name, val, on) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("{s}: {s}", .{ cmd, m });
                }
                st = 1;
                continue;
            };
            if (export_opt) |ex| {
                if (ex) sh.exportVar(name) catch {} else sh.unexportVar(name);
            }
            if (readonly) sh.setReadonly(name) catch {};
            continue;
        }
        if (attr_i != null or attr_l != null or attr_u != null) {
            sh.setAttrs(name, attr_i, attr_l, attr_u) catch {};
        }
        if (val) |v| {
            var combined: ?[]u8 = null;
            defer if (combined) |c| sh.allocator.free(c);
            const eff: []const u8 = if (append and sh.isInteger(name)) blk: {
                const prev = sh.getVarSlice(name) orelse "0";
                const p = if (prev.len == 0) "0" else prev;
                combined = std.fmt.allocPrint(sh.allocator, "({s})+({s})", .{ p, v }) catch return 1;
                break :blk combined.?;
            } else if (append) blk: {
                const prev = sh.getVarSlice(name) orelse "";
                combined = std.fmt.allocPrint(sh.allocator, "{s}{s}", .{ prev, v }) catch return 1;
                break :blk combined.?;
            } else v;
            sh.setVar(name, eff) catch {
                if (sh.takeLastVarError()) |m| {
                    defer sh.allocator.free(m);
                    sh.errPrint("{s}: {s}", .{ cmd, m });
                }
                st = 1;
                continue;
            };
        }
        if (export_opt) |ex| {
            if (ex) sh.exportVar(name) catch {} else sh.unexportVar(name);
        }
        if (readonly) sh.setReadonly(name) catch {};
    }
    return st;
}

fn matchesFilter(
    v: *const shell_mod.Var,
    indexed: bool,
    assoc: bool,
    readonly: bool,
    export_opt: ?bool,
    attr_i: ?bool,
    attr_l: ?bool,
    attr_u: ?bool,
    attr_n: ?bool,
) bool {
    if (indexed and (v.array == null or v.array.? != .indexed)) return false;
    if (assoc and (v.array == null or v.array.? != .assoc)) return false;
    if (readonly and !v.readonly) return false;
    if (export_opt == true and !v.exported) return false;
    if (attr_i == true and !v.integer) return false;
    if (attr_l == true and !v.lower) return false;
    if (attr_u == true and !v.upper) return false;
    if (attr_n == true and !v.nameref) return false;
    return true;
}

pub fn declare(sh: *Shell, args: []const []const u8) i32 {
    return run(sh, args, false);
}

pub fn local(sh: *Shell, args: []const []const u8) i32 {
    if (!sh.inFunction()) {
        sh.errMsg("local: can only be used in a function");
        return 1;
    }
    return run(sh, args, true);
}
