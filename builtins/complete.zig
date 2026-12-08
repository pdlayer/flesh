//! `complete`, `compgen`, and `compopt` builtins (bash-compatible).

const std = @import("std");
const sys = @import("../sys.zig");
const pattern = @import("../pattern.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;
const CompSpec = shell_mod.CompSpec;

pub const keywords = [_][]const u8{
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!",
};

const ShortAction = struct { flag: u8, action: []const u8 };
const short_actions = [_]ShortAction{
    .{ .flag = 'a', .action = "alias" },
    .{ .flag = 'b', .action = "builtin" },
    .{ .flag = 'c', .action = "command" },
    .{ .flag = 'd', .action = "directory" },
    .{ .flag = 'e', .action = "export" },
    .{ .flag = 'f', .action = "file" },
    .{ .flag = 'g', .action = "group" },
    .{ .flag = 'j', .action = "job" },
    .{ .flag = 'k', .action = "keyword" },
    .{ .flag = 's', .action = "service" },
    .{ .flag = 'u', .action = "user" },
    .{ .flag = 'v', .action = "variable" },
};

const all_actions = [_][]const u8{
    "alias",    "arrayvar", "binding",   "builtin",  "command", "directory", "disabled", "enabled", "export", "file",
    "function", "group",    "helptopic", "hostname", "job",     "keyword",   "running",  "service", "setopt", "shopt",
    "signal",   "stopped",  "user",      "variable",
};

const comp_options = [_][]const u8{
    "bashdefault", "default", "dirnames", "filenames", "fullquote", "noquote", "nosort", "nospace", "plusdirs",
};

pub const Context = struct {
    line: []const u8 = "",
    point: usize = 0,
    cword: usize = 0,
    command: []const u8 = "",
    word: []const u8 = "",
    prev: []const u8 = "",
    words: []const []const u8 = &.{},
};

fn isValidAction(s: []const u8) bool {
    for (all_actions) |a| if (std.mem.eql(u8, a, s)) return true;
    return false;
}

fn isValidCompOpt(s: []const u8) bool {
    for (comp_options) |o| if (std.mem.eql(u8, o, s)) return true;
    return false;
}

pub fn cloneCompSpec(allocator: std.mem.Allocator, src: *const CompSpec) !CompSpec {
    var out: CompSpec = .{};
    errdefer out.deinit(allocator);
    for (src.actions.items) |a| try out.actions.append(allocator, try allocator.dupe(u8, a));
    if (src.wordlist) |w| out.wordlist = try allocator.dupe(u8, w);
    if (src.function) |f| out.function = try allocator.dupe(u8, f);
    if (src.command) |c| out.command = try allocator.dupe(u8, c);
    if (src.filter) |f| out.filter = try allocator.dupe(u8, f);
    if (src.prefix.len > 0) out.prefix = try allocator.dupe(u8, src.prefix);
    if (src.suffix.len > 0) out.suffix = try allocator.dupe(u8, src.suffix);
    for (src.options.items) |o| try out.options.append(allocator, try allocator.dupe(u8, o));
    return out;
}

fn isDefaultSpec(s: *const CompSpec) bool {
    return s.actions.items.len == 0 and s.wordlist == null and s.function == null and
        s.command == null and s.filter == null and s.prefix.len == 0 and s.suffix.len == 0 and
        s.options.items.len == 0;
}

pub fn pathCommands(sh: *const Shell, allocator: std.mem.Allocator, prefix: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);
    const path = sh.getVarSlice("PATH") orelse return try out.toOwnedSlice(allocator);
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const z = try sys.cstr(allocator, dir);
        defer allocator.free(z);
        const d = std.c.opendir(z.ptr) orelse continue;
        defer _ = std.c.closedir(d);
        while (std.c.readdir(d)) |ent| {
            const name_z: [*:0]const u8 = @ptrCast(&ent.name);
            const name = std.mem.span(name_z);
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
            defer allocator.free(full);
            if (sys.isExecutable(allocator, full)) {
                try out.append(allocator, try allocator.dupe(u8, name));
            }
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn paths(sh: *const Shell, allocator: std.mem.Allocator, word: []const u8, dirs_only: bool) ![][]u8 {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const shown_dir: []const u8 = if (slash) |s| word[0 .. s + 1] else "";
    const name_prefix: []const u8 = if (slash) |s| word[s + 1 ..] else word;

    const real_dir: []u8 = if (shown_dir.len > 0 and shown_dir[0] == '~') blk: {
        const home = sh.getVarSlice("HOME") orelse "";
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ home, shown_dir[1..] });
    } else try allocator.dupe(u8, shown_dir);
    defer allocator.free(real_dir);

    const read_from = if (real_dir.len == 0) "." else real_dir;
    const z = try sys.cstr(allocator, read_from);
    defer allocator.free(z);
    const d = std.c.opendir(z.ptr) orelse return try allocator.alloc([]u8, 0);
    defer _ = std.c.closedir(d);

    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);
    while (std.c.readdir(d)) |ent| {
        const name_z: [*:0]const u8 = @ptrCast(&ent.name);
        const name = std.mem.span(name_z);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (!std.mem.startsWith(u8, name, name_prefix)) continue;
        if (name.len > 0 and name[0] == '.' and (name_prefix.len == 0 or name_prefix[0] != '.')) continue;
        if (dirs_only) {
            const full = try std.fmt.allocPrint(allocator, "{s}{s}", .{ real_dir, name });
            defer allocator.free(full);
            if (!sys.isDir(allocator, full)) continue;
        }
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}", .{ shown_dir, name }));
    }
    return try out.toOwnedSlice(allocator);
}

pub fn isDirShown(sh: *const Shell, allocator: std.mem.Allocator, shown: []const u8) bool {
    if (shown.len > 0 and shown[0] == '~') {
        const home = sh.getVarSlice("HOME") orelse "";
        const real = std.fmt.allocPrint(allocator, "{s}{s}", .{ home, shown[1..] }) catch return false;
        defer allocator.free(real);
        return sys.isDir(allocator, real);
    }
    return sys.isDir(allocator, shown);
}

fn readColonField(allocator: std.mem.Allocator, path: []const u8, field: usize) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    const fd = sys.openPath(allocator, path, .{ .ACCMODE = .RDONLY }) catch return try out.toOwnedSlice(allocator);
    const data = blk: {
        defer sys.close(fd);
        break :blk sys.readToEnd(allocator, fd) catch return try out.toOwnedSlice(allocator);
    };
    defer allocator.free(data);
    var lit = std.mem.splitScalar(u8, data, '\n');
    while (lit.next()) |line| {
        const tr = std.mem.trimStart(u8, line, " \t");
        if (tr.len == 0 or tr[0] == '#') continue;
        var fit = std.mem.splitScalar(u8, line, ':');
        var idx: usize = 0;
        while (fit.next()) |f| : (idx += 1) {
            if (idx == field) {
                if (f.len > 0) try out.append(allocator, try allocator.dupe(u8, f));
                break;
            }
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn actionWords(sh: *const Shell, allocator: std.mem.Allocator, action: []const u8, word: []const u8) ![][]u8 {
    if (std.mem.eql(u8, action, "file")) return paths(sh, allocator, word, false);
    if (std.mem.eql(u8, action, "directory")) return paths(sh, allocator, word, true);

    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);

    if (std.mem.eql(u8, action, "alias")) {
        var it = sh.aliases.keyIterator();
        while (it.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
    } else if (std.mem.eql(u8, action, "builtin") or std.mem.eql(u8, action, "enabled") or std.mem.eql(u8, action, "helptopic")) {
        var it = sh.builtins.keyIterator();
        while (it.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
    } else if (std.mem.eql(u8, action, "function")) {
        var it = sh.functions.keyIterator();
        while (it.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
    } else if (std.mem.eql(u8, action, "keyword")) {
        for (keywords) |kw| if (std.mem.startsWith(u8, kw, word)) try out.append(allocator, try allocator.dupe(u8, kw));
    } else if (std.mem.eql(u8, action, "command")) {
        var ait = sh.aliases.keyIterator();
        while (ait.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
        var bit = sh.builtins.keyIterator();
        while (bit.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
        var fit = sh.functions.keyIterator();
        while (fit.next()) |k| if (std.mem.startsWith(u8, k.*, word)) try out.append(allocator, try allocator.dupe(u8, k.*));
        for (keywords) |kw| if (std.mem.startsWith(u8, kw, word)) try out.append(allocator, try allocator.dupe(u8, kw));
        const cmds = try pathCommands(sh, allocator, word);
        defer allocator.free(cmds);
        try out.appendSlice(allocator, cmds);
    } else if (std.mem.eql(u8, action, "variable")) {
        const sorted = try sh.varsSorted(allocator);
        defer allocator.free(sorted);
        for (sorted) |vp| if (std.mem.startsWith(u8, vp.name, word)) try out.append(allocator, try allocator.dupe(u8, vp.name));
    } else if (std.mem.eql(u8, action, "export")) {
        const sorted = try sh.varsSorted(allocator);
        defer allocator.free(sorted);
        for (sorted) |vp| if (vp.@"var".exported and std.mem.startsWith(u8, vp.name, word)) try out.append(allocator, try allocator.dupe(u8, vp.name));
    } else if (std.mem.eql(u8, action, "user")) {
        const all = try readColonField(allocator, "/etc/passwd", 0);
        defer {
            for (all) |s| allocator.free(s);
            allocator.free(all);
        }
        for (all) |u| if (std.mem.startsWith(u8, u, word)) try out.append(allocator, try allocator.dupe(u8, u));
    } else if (std.mem.eql(u8, action, "group")) {
        const all = try readColonField(allocator, "/etc/group", 0);
        defer {
            for (all) |s| allocator.free(s);
            allocator.free(all);
        }
        for (all) |g| if (std.mem.startsWith(u8, g, word)) try out.append(allocator, try allocator.dupe(u8, g));
    } else if (std.mem.eql(u8, action, "signal")) {
        const sigs = try sys.allSignals(allocator);
        defer {
            for (sigs) |s| allocator.free(s.name);
            allocator.free(sigs);
        }
        for (sigs) |s| {
            const full = try std.fmt.allocPrint(allocator, "SIG{s}", .{s.name});
            if (std.mem.startsWith(u8, full, word)) {
                try out.append(allocator, full);
            } else {
                allocator.free(full);
            }
        }
    } else if (std.mem.eql(u8, action, "setopt")) {
        for (shell_mod.option_names) |spec| if (std.mem.startsWith(u8, spec.name, word)) try out.append(allocator, try allocator.dupe(u8, spec.name));
    }
    return try out.toOwnedSlice(allocator);
}

fn expandWordlist(sh: *Shell, allocator: std.mem.Allocator, list: []const u8) ![][]u8 {
    var needs_expand = false;
    for (list) |c| {
        if (c == '$' or c == '\'' or c == '"' or c == '`' or c == '\\') {
            needs_expand = true;
            break;
        }
    }
    if (!needs_expand) {
        const ifs = sh.ifsSlice();
        var out: std.ArrayList([]u8) = .empty;
        errdefer freeList(allocator, &out);
        var i: usize = 0;
        while (i < list.len) {
            while (i < list.len and std.mem.indexOfScalar(u8, ifs, list[i]) != null) : (i += 1) {}
            const start = i;
            while (i < list.len and std.mem.indexOfScalar(u8, ifs, list[i]) == null) : (i += 1) {}
            if (i > start) try out.append(allocator, try allocator.dupe(u8, list[start..i]));
        }
        return try out.toOwnedSlice(allocator);
    }

    const p = sys.pipe() catch return try allocator.alloc([]u8, 0);
    const pid = sys.fork() catch {
        sys.close(p.r);
        sys.close(p.w);
        return try allocator.alloc([]u8, 0);
    };
    if (pid == 0) {
        sh.enterChild();
        sys.setAlarm(3);
        sys.close(p.r);
        if (sys.openPath(sh.allocator, "/dev/null", .{ .ACCMODE = .RDWR })) |nfd| {
            sys.dup2(nfd, 0) catch {};
            sys.dup2(nfd, 2) catch {};
            sys.close(nfd);
        } else |_| {}
        sys.dup2(p.w, 1) catch {};
        sys.close(p.w);
        const src = std.fmt.allocPrint(sh.allocator, "set -- {s}", .{list}) catch sys.exitNow(1);
        _ = sh.runSource(src);
        for (sh.positional.items) |pos_item| {
            sys.writeAll(1, pos_item) catch {};
            sys.writeAll(1, "\x00") catch {};
        }
        sh.exitChild();
    }
    sys.close(p.w);
    const raw = try sys.readToEnd(allocator, p.r);
    defer allocator.free(raw);
    sys.close(p.r);
    _ = sys.waitPid(pid);

    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |w| {
        if (w.len > 0) try out.append(allocator, try allocator.dupe(u8, w));
    }
    return try out.toOwnedSlice(allocator);
}

const HelperOut = struct {
    words: std.ArrayList([]u8) = .empty,
    opts: std.ArrayList(shell_mod.CompOptChange) = .empty,
    loaded: bool = false,

    fn deinit(self: *HelperOut, allocator: std.mem.Allocator) void {
        for (self.words.items) |w| allocator.free(w);
        self.words.deinit(allocator);
        for (self.opts.items) |o| allocator.free(o.name);
        self.opts.deinit(allocator);
    }
};

fn runHelper(sh: *Shell, allocator: std.mem.Allocator, helper: []const u8, ctx: *const Context, is_function: bool) !HelperOut {
    const p = sys.pipe() catch return .{};
    const pid = sys.fork() catch {
        sys.close(p.r);
        sys.close(p.w);
        return .{};
    };
    if (pid == 0) {
        sh.enterChild();
        sys.setAlarm(3);
        sys.close(p.r);
        if (sys.openPath(sh.allocator, "/dev/null", .{ .ACCMODE = .RDWR })) |nfd| {
            sys.dup2(nfd, 0) catch {};
            sys.dup2(nfd, 2) catch {};
            sys.close(nfd);
        } else |_| {}
        sys.dup2(p.w, 1) catch {};
        sys.close(p.w);

        const arrays = sh.opts.arrays;
        var setup: std.ArrayList(u8) = .empty;
        if (arrays) {
            setup.appendSlice(sh.allocator, "COMP_WORDS=(") catch {};
            for (ctx.words, 0..) |w, idx| {
                if (idx > 0) setup.append(sh.allocator, ' ') catch {};
                const q = vars_cmd.shellQuote(sh.allocator, w) catch continue;
                setup.appendSlice(sh.allocator, q) catch {};
            }
            setup.appendSlice(sh.allocator, "); COMPREPLY=(); ") catch {};
        }
        const ql = vars_cmd.shellQuote(sh.allocator, ctx.line) catch "''";
        const rest_setup = std.fmt.allocPrint(sh.allocator, "COMP_LINE={s}; COMP_POINT={d}; COMP_CWORD={d}; COMP_KEY=9; COMP_TYPE=9", .{ ql, ctx.point, ctx.cword }) catch "";
        setup.appendSlice(sh.allocator, rest_setup) catch {};
        _ = sh.runSource(setup.items);

        sh.comp_opts = .empty;
        const qc = vars_cmd.shellQuote(sh.allocator, ctx.command) catch "''";
        const qw = vars_cmd.shellQuote(sh.allocator, ctx.word) catch "''";
        const qp = vars_cmd.shellQuote(sh.allocator, ctx.prev) catch "''";
        const call = std.fmt.allocPrint(sh.allocator, "{s} {s} {s} {s}", .{ helper, qc, qw, qp }) catch "";
        _ = sh.runSource(call);

        var loaded = false;
        if (is_function and sh.status == 124) {
            if (sh.completions.getPtr(ctx.command)) |sp| {
                if (sp.function) |f| {
                    if (!std.mem.eql(u8, f, helper)) {
                        loaded = true;
                        if (arrays) _ = sh.runSource("COMPREPLY=()");
                        const call2 = std.fmt.allocPrint(sh.allocator, "{s} {s} {s} {s}", .{ f, qc, qw, qp }) catch "";
                        _ = sh.runSource(call2);
                    }
                }
            }
        }
        if (arrays) {
            if (sh.arrayValues(sh.allocator, "COMPREPLY")) |vals| {
                for (vals) |v| {
                    sys.writeAll(1, v) catch {};
                    sys.writeAll(1, "\n") catch {};
                }
            } else |_| {}
        }
        if (sh.comp_opts) |co| {
            for (co.items) |c| {
                const line = std.fmt.allocPrint(sh.allocator, "\x1eopt {c}{s}\n", .{ @as(u8, if (c.on) '-' else '+'), c.name }) catch continue;
                sys.writeAll(1, line) catch {};
            }
        }
        if (loaded) sys.writeAll(1, "\x1eloaded\n") catch {};
        sh.exitChild();
    }

    sys.close(p.w);
    const raw = try sys.readToEnd(allocator, p.r);
    defer allocator.free(raw);
    sys.close(p.r);
    _ = sys.waitPid(pid);

    var res: HelperOut = .{};
    errdefer res.deinit(allocator);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == 0x1e) {
            const ctl = line[1..];
            if (std.mem.startsWith(u8, ctl, "opt ") and ctl.len > 5) {
                try res.opts.append(allocator, .{
                    .on = ctl[4] == '-',
                    .name = try allocator.dupe(u8, ctl[5..]),
                });
            } else if (std.mem.eql(u8, ctl, "loaded")) {
                res.loaded = true;
            }
        } else {
            try res.words.append(allocator, try allocator.dupe(u8, line));
        }
    }
    return res;
}

fn applyOpts(allocator: std.mem.Allocator, spec: *CompSpec, changes: []const shell_mod.CompOptChange) !void {
    for (changes) |ch| {
        var wi: usize = 0;
        for (spec.options.items) |o| {
            if (std.mem.eql(u8, o, ch.name)) {
                allocator.free(o);
            } else {
                spec.options.items[wi] = o;
                wi += 1;
            }
        }
        spec.options.shrinkRetainingCapacity(wi);
        if (ch.on) try spec.options.append(allocator, try allocator.dupe(u8, ch.name));
    }
}

fn hasOpt(spec: *const CompSpec, name: []const u8) bool {
    for (spec.options.items) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

pub fn generate(sh: *Shell, allocator: std.mem.Allocator, spec: *CompSpec, word: []const u8, ctx: ?*const Context) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);

    for (spec.actions.items) |a| {
        const ws = try actionWords(sh, allocator, a, word);
        defer allocator.free(ws);
        try out.appendSlice(allocator, ws);
    }
    if (spec.wordlist) |list| {
        const ws = try expandWordlist(sh, allocator, list);
        defer allocator.free(ws);
        for (ws) |w| {
            if (std.mem.startsWith(u8, w, word)) {
                try out.append(allocator, w);
            } else {
                allocator.free(w);
            }
        }
    }
    if (ctx) |c| {
        if (spec.function) |f| {
            var r = try runHelper(sh, allocator, f, c, true);
            defer r.deinit(allocator);
            for (r.words.items) |w| try out.append(allocator, try allocator.dupe(u8, w));
            try applyOpts(sh.allocator, spec, r.opts.items);
            if (r.loaded and c.command.len > 0) {
                try sh.pending_comp_loads.append(sh.allocator, try sh.allocator.dupe(u8, c.command));
            }
        }
        if (spec.command) |cmd| {
            var r = try runHelper(sh, allocator, cmd, c, false);
            defer r.deinit(allocator);
            for (r.words.items) |w| try out.append(allocator, try allocator.dupe(u8, w));
        }
    }
    if (spec.filter) |flt| {
        const invert = flt.len > 0 and flt[0] == '!';
        const raw_pat = if (invert) flt[1..] else flt;
        var pat_buf: std.ArrayList(u8) = .empty;
        defer pat_buf.deinit(allocator);
        for (raw_pat) |ch| {
            if (ch == '&') try pat_buf.appendSlice(allocator, word) else try pat_buf.append(allocator, ch);
        }
        const mo = sh.opts.matchOpts(false);
        var wi: usize = 0;
        for (out.items) |cand| {
            if (pattern.matchesWith(allocator, pat_buf.items, cand, mo) == invert) {
                out.items[wi] = cand;
                wi += 1;
            } else {
                allocator.free(cand);
            }
        }
        out.shrinkRetainingCapacity(wi);
    }
    if (hasOpt(spec, "plusdirs")) {
        const ds = try paths(sh, allocator, word, true);
        defer allocator.free(ds);
        try out.appendSlice(allocator, ds);
    }
    if (out.items.len == 0 and (hasOpt(spec, "default") or hasOpt(spec, "bashdefault"))) {
        const fs = try paths(sh, allocator, word, false);
        defer allocator.free(fs);
        try out.appendSlice(allocator, fs);
    }
    if (out.items.len == 0 and hasOpt(spec, "dirnames")) {
        const ds = try paths(sh, allocator, word, true);
        defer allocator.free(ds);
        try out.appendSlice(allocator, ds);
    }
    if (!hasOpt(spec, "nosort")) {
        std.mem.sort([]u8, out.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
    }
    // Dedup consecutive
    var wi: usize = 0;
    for (out.items) |cand| {
        if (wi > 0 and std.mem.eql(u8, out.items[wi - 1], cand)) {
            allocator.free(cand);
        } else {
            out.items[wi] = cand;
            wi += 1;
        }
    }
    out.shrinkRetainingCapacity(wi);

    if (spec.prefix.len > 0 or spec.suffix.len > 0) {
        for (out.items) |*cand| {
            const wrapped = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ spec.prefix, cand.*, spec.suffix });
            allocator.free(cand.*);
            cand.* = wrapped;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn parseSpec(
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const []const u8,
    spec: *CompSpec,
    flags: *std.ArrayList(u8),
    err_out: *?[]u8,
) ![]const []const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return args[i + 1 ..];
        if (a.len <= 1 or a[0] != '-') break;
        var j: usize = 1;
        while (j < a.len) {
            const c = a[j];
            const needs_arg = switch (c) {
                'o', 'A', 'W', 'F', 'C', 'X', 'P', 'S', 'G' => true,
                else => false,
            };
            var val: []const u8 = "";
            if (needs_arg) {
                if (j + 1 < a.len) {
                    val = a[j + 1 ..];
                    j = a.len;
                } else {
                    i += 1;
                    if (i >= args.len) {
                        err_out.* = try std.fmt.allocPrint(allocator, "{s}: -{c}: option requires an argument", .{ name, c });
                        return error.BadArgs;
                    }
                    val = args[i];
                    j = a.len;
                }
            } else {
                j += 1;
            }
            switch (c) {
                'o' => try spec.options.append(allocator, try allocator.dupe(u8, val)),
                'A' => {
                    if (!isValidAction(val)) {
                        err_out.* = try std.fmt.allocPrint(allocator, "{s}: {s}: invalid action name", .{ name, val });
                        return error.BadArgs;
                    }
                    try spec.actions.append(allocator, try allocator.dupe(u8, val));
                },
                'W' => {
                    if (spec.wordlist) |old| allocator.free(old);
                    spec.wordlist = try allocator.dupe(u8, val);
                },
                'F' => {
                    if (spec.function) |old| allocator.free(old);
                    spec.function = try allocator.dupe(u8, val);
                },
                'C' => {
                    if (spec.command) |old| allocator.free(old);
                    spec.command = try allocator.dupe(u8, val);
                },
                'X' => {
                    if (spec.filter) |old| allocator.free(old);
                    spec.filter = try allocator.dupe(u8, val);
                },
                'P' => {
                    if (spec.prefix.len > 0) allocator.free(spec.prefix);
                    spec.prefix = try allocator.dupe(u8, val);
                },
                'S' => {
                    if (spec.suffix.len > 0) allocator.free(spec.suffix);
                    spec.suffix = try allocator.dupe(u8, val);
                },
                'G' => {
                    try spec.actions.append(allocator, try allocator.dupe(u8, "file"));
                    if (spec.filter) |old| allocator.free(old);
                    spec.filter = try std.fmt.allocPrint(allocator, "!{s}", .{val});
                },
                'p', 'r', 'D', 'E', 'I' => try flags.append(allocator, c),
                else => {
                    var found: ?[]const u8 = null;
                    for (short_actions) |sa| {
                        if (sa.flag == c) {
                            found = sa.action;
                            break;
                        }
                    }
                    if (found) |act| {
                        try spec.actions.append(allocator, try allocator.dupe(u8, act));
                    } else {
                        err_out.* = try std.fmt.allocPrint(allocator, "{s}: -{c}: invalid option", .{ name, c });
                        return error.BadArgs;
                    }
                },
            }
        }
    }
    return args[i..];
}

fn printSpec(allocator: std.mem.Allocator, name: []const u8, s: *const CompSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "complete");
    for (s.options.items) |o| {
        const p = try std.fmt.allocPrint(allocator, " -o {s}", .{o});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    for (s.actions.items) |a| {
        var short_ch: ?u8 = null;
        for (short_actions) |sa| {
            if (std.mem.eql(u8, sa.action, a)) {
                short_ch = sa.flag;
                break;
            }
        }
        const p = if (short_ch) |ch|
            try std.fmt.allocPrint(allocator, " -{c}", .{ch})
        else
            try std.fmt.allocPrint(allocator, " -A {s}", .{a});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.wordlist) |w| {
        const q = try vars_cmd.shellQuote(allocator, w);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -W {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.filter) |f| {
        const q = try vars_cmd.shellQuote(allocator, f);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -X {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.function) |f| {
        const q = try vars_cmd.shellQuote(allocator, f);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -F {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.command) |c| {
        const q = try vars_cmd.shellQuote(allocator, c);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -C {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.prefix.len > 0) {
        const q = try vars_cmd.shellQuote(allocator, s.prefix);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -P {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    if (s.suffix.len > 0) {
        const q = try vars_cmd.shellQuote(allocator, s.suffix);
        defer allocator.free(q);
        const p = try std.fmt.allocPrint(allocator, " -S {s}", .{q});
        defer allocator.free(p);
        try out.appendSlice(allocator, p);
    }
    const shown = if (std.mem.eql(u8, name, "_default"))
        "-D"
    else if (std.mem.eql(u8, name, "_empty"))
        "-E"
    else if (std.mem.eql(u8, name, "_initial"))
        "-I"
    else
        name;
    try out.append(allocator, ' ');
    try out.appendSlice(allocator, shown);
    return try out.toOwnedSlice(allocator);
}

pub fn complete(sh: *Shell, args: []const []const u8) i32 {
    var spec: CompSpec = .{};
    defer spec.deinit(sh.allocator);
    var flags: std.ArrayList(u8) = .empty;
    defer flags.deinit(sh.allocator);
    var err_msg: ?[]u8 = null;

    const rest = parseSpec(sh.allocator, "complete", args[1..], &spec, &flags, &err_msg) catch {
        if (err_msg) |m| {
            defer sh.allocator.free(m);
            sh.errMsg(m);
        }
        return 2;
    };

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.allocator);
    for (rest) |r| names.append(sh.allocator, r) catch return 1;
    if (std.mem.indexOfScalar(u8, flags.items, 'D') != null) names.append(sh.allocator, "_default") catch return 1;
    if (std.mem.indexOfScalar(u8, flags.items, 'E') != null) names.append(sh.allocator, "_empty") catch return 1;
    if (std.mem.indexOfScalar(u8, flags.items, 'I') != null) names.append(sh.allocator, "_initial") catch return 1;

    if (std.mem.indexOfScalar(u8, flags.items, 'r') != null) {
        if (names.items.len == 0) {
            var it = sh.completions.iterator();
            while (it.next()) |kv| {
                sh.allocator.free(kv.key_ptr.*);
                kv.value_ptr.deinit(sh.allocator);
            }
            sh.completions.clearRetainingCapacity();
        } else {
            for (names.items) |n| {
                if (sh.completions.fetchRemove(n)) |kv| {
                    var v = kv.value;
                    sh.allocator.free(kv.key);
                    v.deinit(sh.allocator);
                }
            }
        }
        return 0;
    }

    if (std.mem.indexOfScalar(u8, flags.items, 'p') != null or (names.items.len == 0 and isDefaultSpec(&spec))) {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(sh.allocator);
        if (names.items.len == 0) {
            var it = sh.completions.keyIterator();
            while (it.next()) |k| keys.append(sh.allocator, k.*) catch {};
        } else {
            for (names.items) |n| keys.append(sh.allocator, n) catch {};
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        var st: i32 = 0;
        for (keys.items) |k| {
            if (sh.completions.getPtr(k)) |s| {
                const line = printSpec(sh.allocator, k, s) catch continue;
                defer sh.allocator.free(line);
                out.appendSlice(sh.allocator, line) catch {};
                out.append(sh.allocator, '\n') catch {};
            } else {
                sh.errPrint("complete: {s}: no completion specification", .{k});
                st = 1;
            }
        }
        _ = sh.writeOut(out.items);
        return st;
    }

    if (names.items.len == 0) {
        return reg.usage(sh, "complete", "usage: complete [-abcdefgjksuv] [-o option] [-A action] [-W wordlist] [-F function] [-C command] [-X filter] [-P prefix] [-S suffix] name...");
    }

    for (names.items) |n| {
        const cloned = cloneCompSpec(sh.allocator, &spec) catch return 1;
        const gop = sh.completions.getOrPut(sh.allocator, n) catch {
            var mut_c = cloned;
            mut_c.deinit(sh.allocator);
            return 1;
        };
        if (gop.found_existing) {
            gop.value_ptr.deinit(sh.allocator);
        } else {
            gop.key_ptr.* = sh.allocator.dupe(u8, n) catch return 1;
        }
        gop.value_ptr.* = cloned;
    }
    return 0;
}

pub fn compgen(sh: *Shell, args: []const []const u8) i32 {
    var spec: CompSpec = .{};
    defer spec.deinit(sh.allocator);
    var flags: std.ArrayList(u8) = .empty;
    defer flags.deinit(sh.allocator);
    var err_msg: ?[]u8 = null;

    const rest = parseSpec(sh.allocator, "compgen", args[1..], &spec, &flags, &err_msg) catch {
        if (err_msg) |m| {
            defer sh.allocator.free(m);
            sh.errMsg(m);
        }
        return 2;
    };
    const word: []const u8 = if (rest.len > 0) rest[0] else "";
    const ctx: Context = .{ .word = word };
    const found = generate(sh, sh.allocator, &spec, word, &ctx) catch return 1;
    defer {
        for (found) |f| sh.allocator.free(f);
        sh.allocator.free(found);
    }
    if (found.len == 0) return 1;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (found) |f| {
        out.appendSlice(sh.allocator, f) catch return 1;
        out.append(sh.allocator, '\n') catch return 1;
    }
    _ = sh.writeOut(out.items);
    return 0;
}

pub fn compopt(sh: *Shell, args: []const []const u8) i32 {
    var changes: std.ArrayList(shell_mod.CompOptChange) = .empty;
    defer {
        for (changes.items) |c| sh.allocator.free(c.name);
        changes.deinit(sh.allocator);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.allocator);

    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "+o")) {
            if (i + 1 >= args.len) {
                sh.errPrint("compopt: {s}: option requires an argument", .{a});
                return 2;
            }
            const o = args[i + 1];
            if (!isValidCompOpt(o)) {
                sh.errPrint("compopt: {s}: invalid option name", .{o});
                return 2;
            }
            changes.append(sh.allocator, .{
                .on = std.mem.eql(u8, a, "-o"),
                .name = sh.allocator.dupe(u8, o) catch return 1,
            }) catch return 1;
            i += 2;
            continue;
        } else if (std.mem.eql(u8, a, "-D")) {
            names.append(sh.allocator, "_default") catch return 1;
        } else if (std.mem.eql(u8, a, "-E")) {
            names.append(sh.allocator, "_empty") catch return 1;
        } else if (std.mem.eql(u8, a, "-I")) {
            names.append(sh.allocator, "_initial") catch return 1;
        } else if (std.mem.eql(u8, a, "--")) {
            names.appendSlice(sh.allocator, args[i + 1 ..]) catch return 1;
            break;
        } else if (a.len > 1 and a[0] == '-') {
            sh.errPrint("compopt: {s}: invalid option\ncompopt: usage: compopt [-o|+o option] [-DEI] [name ...]", .{a});
            return 2;
        } else {
            names.append(sh.allocator, a) catch return 1;
        }
        i += 1;
    }

    if (names.items.len == 0) {
        if (sh.comp_opts) |*cur| {
            for (changes.items) |ch| {
                cur.append(sh.allocator, .{
                    .on = ch.on,
                    .name = sh.allocator.dupe(u8, ch.name) catch return 1,
                }) catch return 1;
            }
            return 0;
        }
        sh.errMsg("compopt: not currently executing completion function");
        return 1;
    }

    var st: i32 = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sh.allocator);
    for (names.items) |n| {
        const spec = sh.completions.getPtr(n) orelse {
            sh.errPrint("compopt: {s}: no completion specification", .{n});
            st = 1;
            continue;
        };
        if (changes.items.len == 0) {
            out.appendSlice(sh.allocator, "compopt") catch return 1;
            for (comp_options) |o| {
                const sign: u8 = if (hasOpt(spec, o)) '-' else '+';
                const part = std.fmt.allocPrint(sh.allocator, " {c}o {s}", .{ sign, o }) catch return 1;
                defer sh.allocator.free(part);
                out.appendSlice(sh.allocator, part) catch return 1;
            }
            const shown = if (std.mem.eql(u8, n, "_default"))
                "-D"
            else if (std.mem.eql(u8, n, "_empty"))
                "-E"
            else if (std.mem.eql(u8, n, "_initial"))
                "-I"
            else
                n;
            const tail = std.fmt.allocPrint(sh.allocator, " {s}\n", .{shown}) catch return 1;
            defer sh.allocator.free(tail);
            out.appendSlice(sh.allocator, tail) catch return 1;
        } else {
            applyOpts(sh.allocator, spec, changes.items) catch return 1;
        }
    }
    _ = sh.writeOut(out.items);
    return st;
}

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
}
