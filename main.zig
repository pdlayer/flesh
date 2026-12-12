const std = @import("std");
const build_options = @import("build_options");

const term = @import("term.zig");
const keys = @import("keys.zig");
const width = @import("width.zig");
const crc = @import("crc.zig");
const history = @import("history.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const sys = @import("sys.zig");
const regex = @import("regex.zig");
const pattern = @import("pattern.zig");
const jobs = @import("jobs.zig");
const traps = @import("traps.zig");
const arith = @import("arith.zig");
const shell = @import("shell.zig");
const redirect = @import("redirect.zig");
const bash = @import("bash.zig");
const expand = @import("expand.zig");
const exec = @import("exec.zig");
const builtins = @import("builtins/registry.zig");
const vars_builtin = @import("builtins/vars.zig");
const style = @import("style.zig");
const dump = @import("dump.zig");
const startup = @import("startup.zig");

const editor_mod = @import("editor.zig");
const highlight_mod = @import("highlight.zig");
const complete_mod = @import("complete.zig");
const prompt_mod = @import("prompt.zig");

const Shell = shell.Shell;

pub const std_options: std.Options = .{
    .allow_stack_tracing = false,
    .enable_segfault_handler = false,
    .signal_stack_size = null,
};

const help_text =
    \\usage: flesh [options] [script [args...]]
    \\       flesh [options] -c command [name [args...]]
    \\
    \\  -c command   run the command string and exit
    \\  -s           read commands from standard input
    \\  -i           force an interactive shell
    \\  -o name      turn on an option (see `set -o`)
    \\  -aefnuvxC    the usual single-letter shell options
    \\  -l, --login  run as a login shell (read /etc/profile and ~/.profile)
    \\  --posix      strict POSIX mode (also when started as `sh`)
    \\  --bash       turn on all bash extensions (same as `set -o bash`)
    \\  --norc       do not read ~/.fleshrc
    \\  --rcfile FILE
    \\               read FILE instead of ~/.fleshrc
    \\  --dump-history [file]
    \\               print the history log record by record
    \\  --version    print the version
    \\  --help       print this help
    \\
;

const Args = struct {
    command: ?[]const u8 = null,
    script: ?[]const u8 = null,
    rest: []const []const u8 = &.{},
    stdin: bool = false,
    interactive: bool = false,
    login: bool = false,
    norc: bool = false,
    rcfile: ?[]const u8 = null,
};

fn parseArgs(sh: *Shell, argv: []const []const u8) !Args {
    var a: Args = .{};
    var want_command = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--posix")) {
            sh.opts.posix = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--login")) {
            a.login = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--bash")) {
            _ = sh.opts.set("bash", true);
            continue;
        }
        if (std.mem.eql(u8, arg, "--norc")) {
            a.norc = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--rcfile")) {
            if (i + 1 >= argv.len) {
                sh.errMsg("--rcfile: file expected");
                return error.BadArgs;
            }
            i += 1;
            a.rcfile = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--rcfile=")) {
            a.rcfile = arg["--rcfile=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--dump-history")) {
            const opt_file: ?[]const u8 = if (i + 1 < argv.len) argv[i + 1] else null;
            sys.exitNow(dump.dumpHistory(sh.allocator, opt_file));
        }
        if (std.mem.eql(u8, arg, "--version")) {
            const v = std.fmt.allocPrint(sh.allocator, "flesh {s}\n", .{build_options.version}) catch "flesh\n";
            sys.writeAll(1, v) catch {};
            sys.exitNow(0);
        }
        if (std.mem.eql(u8, arg, "--help")) {
            sys.writeAll(1, help_text) catch {};
            sys.exitNow(0);
        }
        if (arg.len > 1 and (arg[0] == '-' or arg[0] == '+')) {
            const on = arg[0] == '-';
            for (arg[1..]) |c| {
                switch (c) {
                    'c' => want_command = true,
                    's' => a.stdin = true,
                    'i' => a.interactive = true,
                    'l' => a.login = true,
                    'o' => {
                        i += 1;
                        if (i >= argv.len) {
                            sh.errMsg("-o: option name expected");
                            return error.BadArgs;
                        }
                        if (!sh.opts.set(argv[i], on)) {
                            sh.errPrint("{s}: unknown option", .{argv[i]});
                            return error.BadArgs;
                        }
                    },
                    else => {
                        if (shell.Options.nameOfFlag(c)) |name| {
                            _ = sh.opts.set(name, on);
                        } else {
                            sh.errPrint("-{c}: unknown option", .{c});
                            return error.BadArgs;
                        }
                    },
                }
            }
            continue;
        }
        break;
    }

    var rest = argv[i..];
    if (want_command) {
        if (rest.len == 0) {
            sh.errMsg("-c: command string expected");
            return error.BadArgs;
        }
        a.command = rest[0];
        rest = rest[1..];
    } else if (!a.stdin and rest.len > 0) {
        a.script = rest[0];
        rest = rest[1..];
    }
    a.rest = rest;
    return a;
}

fn readLineFd(allocator: std.mem.Allocator, fd: i32, partial: *std.ArrayList(u8)) enum { line, eof, intr } {
    var b: [1]u8 = undefined;
    while (true) {
        const n = sys.readSome(fd, &b) catch |e| {
            if (e == error.Interrupted) return .intr;
            break;
        };
        if (n == 0) break;
        partial.append(allocator, b[0]) catch break;
        if (b[0] == '\n') break;
    }
    if (partial.items.len == 0) return .eof;
    return .line;
}

fn warnStopped(sh: *Shell, warned: *bool) bool {
    if (warned.* or !jobs.hasStoppedJobs(sh)) return false;
    warned.* = true;
    sh.errMsg("there are stopped jobs");
    return true;
}

fn wallTime() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

fn monoMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn openHistory(sh: *Shell) void {
    const a = sh.allocator;
    var path_owned: ?[]u8 = null;
    defer if (path_owned) |p| a.free(p);

    var path: []const u8 = "";
    var format: history.Format = .binary;
    var from_var = false;
    if (sh.getVarSlice("HISTFILE")) |p| {
        if (p.len > 0) {
            path = p;
            format = .text;
            from_var = true;
        }
    }
    if (!from_var) {
        const def = history.History.defaultPath(a) catch null orelse return;
        path_owned = def;
        path = def;
    }
    sh.history = history.History.open(a, path, format) catch |e| {
        sh.errPrint("history: {s}: {s}", .{ path, @errorName(e) });
        return;
    };
}

fn recordHistory(sh: *Shell, line_in: []const u8, cwd: []const u8, started_ms: i64) void {
    const a = sh.allocator;
    // `fc` asks for the command it ran to be saved instead of itself.
    const replaced = sh.history_line;
    sh.history_line = null;
    defer if (replaced) |r| a.free(r);
    const line = replaced orelse line_in;
    if (!sh.opts.history) return;
    // A leading space keeps a command out of history, as in other shells.
    if ((line.len > 0 and line[0] == ' ') or std.mem.trim(u8, line, " \t\r\n").len == 0) return;

    const h = if (sh.history) |*hh| hh else return;
    const cmd = std.mem.trimEnd(u8, line, " \t\r\n");
    if (historyIgnored(sh, h, cmd)) return;
    const elapsed = monoMs() - started_ms;
    const duration: u32 = @intCast(@min(@max(elapsed, 0), std.math.maxInt(u32)));
    h.add(
        cmd,
        cwd,
        wallTime(),
        duration,
        sh.status,
        @intCast(sh.shell_pid),
    ) catch |e| {
        sh.errPrint("history: {s}", .{@errorName(e)});
    };
    if (sh.getVarSlice("HISTSIZE")) |sv| {
        if (std.fmt.parseInt(usize, sv, 10)) |n| {
            h.trimTo(n);
        } else |_| {}
    }
}

fn historyIgnored(sh: *Shell, h: *history.History, cmd: []const u8) bool {
    var ignore_dups = false;
    if (sh.getVarSlice("HISTCONTROL")) |control| {
        var it = std.mem.splitScalar(u8, control, ':');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "ignoredups") or std.mem.eql(u8, part, "ignoreboth") or
                std.mem.eql(u8, part, "erasedups"))
            {
                ignore_dups = true;
            }
        }
    }
    if (ignore_dups and h.commands.items.len > 0 and
        std.mem.eql(u8, h.commands.items[h.commands.items.len - 1], cmd))
    {
        return true;
    }
    if (sh.getVarSlice("HISTIGNORE")) |patterns| {
        var it = std.mem.splitScalar(u8, patterns, ':');
        while (it.next()) |pat| {
            if (pat.len == 0) continue;
            if (std.mem.eql(u8, pat, "&")) {
                if (h.commands.items.len > 0 and
                    std.mem.eql(u8, h.commands.items[h.commands.items.len - 1], cmd)) return true;
                continue;
            }
            if (pattern.matches(sh.allocator, pat, cmd)) return true;
        }
    }
    return false;
}

const ExpandedLine = union(enum) {
    unchanged,
    expanded: []u8,
    not_found: []const u8,
};

fn expandHistory(sh: *Shell, line: []const u8) ExpandedLine {
    if (!sh.opts.interactive or sh.opts.posix) return .unchanged;
    if (std.mem.indexOfScalar(u8, line, '!') == null) return .unchanged;
    const h = if (sh.history) |*hh| hh else return .unchanged;
    const res = h.expand(sh.allocator, line) catch return .unchanged;
    switch (res) {
        .not_found => |tok| return .{ .not_found = tok },
        .expanded => |s| {
            if (std.mem.eql(u8, s, line)) {
                sh.allocator.free(s);
                return .unchanged;
            }
            return .{ .expanded = s };
        },
    }
}

fn quoteSingle(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '\'');
    for (s) |b| {
        if (b == '\'') {
            try out.appendSlice(a, "'\\''");
        } else {
            try out.append(a, b);
        }
    }
    try out.append(a, '\'');
    return out.toOwnedSlice(a);
}

/// Completions a Tab loaded on demand in a detached helper (a `complete -D`
/// function returning 124) are loaded here, in the shell itself, so the
/// next Tab finds them ready.
fn loadPendingCompletions(sh: *Shell) void {
    if (sh.pending_comp_loads.items.len == 0) return;
    const a = sh.allocator;
    const loader: ?[]const u8 = if (sh.completions.get("_default")) |spec| spec.function else null;
    const status = sh.status;
    for (sh.pending_comp_loads.items) |name| {
        defer a.free(name);
        const lf = loader orelse continue;
        if (sh.completions.contains(name)) continue;
        const q = quoteSingle(a, name) catch continue;
        defer a.free(q);
        const src = std.fmt.allocPrint(a, "{{ {s} {s} '' {s}; }} </dev/null >/dev/null 2>&1", .{ lf, q, q }) catch continue;
        defer a.free(src);
        _ = sh.runSource(src);
        if (sh.flow != .normal and sh.flow != .exit) sh.flow = .normal;
    }
    sh.pending_comp_loads.clearRetainingCapacity();
    sh.status = status;
}

/// A syntax error shown with the line it is on and a mark under the
/// offending text, in the style of compiler diagnostics:
///
/// ```text
/// flesh: syntax error: unexpected 'fi'
///   |
/// 1 | echo a; fi
///   |         ^^
/// ```
fn prettySyntaxError(
    a: std.mem.Allocator,
    src: []const u8,
    pos_in: usize,
    message: []const u8,
    color: bool,
) ![]u8 {
    const pos = @min(pos_in, src.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..pos], '\n')) |i| i + 1 else 0;
    const line_end = if (std.mem.indexOfScalarPos(u8, src, pos, '\n')) |i| i else src.len;
    var line_no: usize = 1;
    for (src[0..line_start]) |c| {
        if (c == '\n') line_no += 1;
    }
    const text = src[line_start..line_end];

    // Column in display cells up to the error.
    var col: usize = 0;
    var i = line_start;
    while (i < pos) {
        const step = std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
        const end = @min(i + step, pos);
        const cp: u21 = if (end - i == step)
            (std.unicode.utf8Decode(src[i..end]) catch 0xfffd)
        else
            0xfffd;
        col += width.charWidth(cp);
        i = end;
    }

    // Underline the whole token that caused the error.
    var len: usize = 0;
    var j = pos;
    while (j < line_end) {
        const b = src[j];
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') break;
        const step = std.unicode.utf8ByteSequenceLength(b) catch 1;
        j += @min(step, line_end - j);
        len += 1;
    }
    if (len == 0) len = 1;

    var gutter_buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&gutter_buf, "{d}", .{line_no}) catch "1";
    var pad_buf: [24]u8 = undefined;
    const pad = pad_buf[0..digits.len];
    @memset(pad, ' ');
    var sp_buf: [512]u8 = undefined;
    const sp = sp_buf[0..@min(col, sp_buf.len)];
    @memset(sp, ' ');
    var caret_buf: [512]u8 = undefined;
    const carets = caret_buf[0..@min(len, caret_buf.len)];
    @memset(carets, '^');

    const red = if (color) "\x1b[1;31m" else "";
    const bold = if (color) "\x1b[1m" else "";
    const reset = if (color) "\x1b[0m" else "";
    return std.fmt.allocPrint(
        a,
        "flesh: {s}syntax error{s}: {s}{s}{s}\n{s} |\n{d} | {s}\n{s} | {s}{s}{s}{s}\n",
        .{ red, reset, bold, message, reset, pad, line_no, text, pad, sp, red, carets, reset },
    );
}

/// Parses and runs one finished command line from the editor.
/// Returns false when the shell should exit.
fn runLine(sh: *Shell, line: []const u8, warned: *bool) bool {
    const a = sh.allocator;
    const src = std.fmt.allocPrint(a, "{s}\n", .{line}) catch return true;
    defer a.free(src);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var p = parser.Parser.init(a, arena.allocator(), src) catch return true;
    defer p.deinit();
    p.setAliases(&sh.aliases);
    p.setFeatures(sh.opts.features());

    var progs: std.ArrayList(ast.Program) = .empty;
    defer progs.deinit(a);
    while (true) {
        const maybe_prog = p.nextCommand() catch |e| {
            if (e == error.SyntaxError) {
                const msg = prettySyntaxError(a, src, p.diag.pos, p.diag.message, sys.isattyFd(2)) catch null;
                if (msg) |m| {
                    defer a.free(m);
                    sys.writeAll(2, m) catch {};
                }
            }
            sh.status = 2;
            return true;
        };
        const prog = maybe_prog orelse break;
        progs.append(a, prog) catch break;
    }

    sh.setCurrentLine(std.mem.trimEnd(u8, line, " \t\r\n"));
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, sh.current_line, " \t"), "exit")) {
        warned.* = false;
    }
    for (progs.items) |prog| {
        _ = exec.runProgram(sh, prog);
        switch (sh.flow) {
            .exit => {
                if (warnStopped(sh, warned)) {
                    sh.flow = .normal;
                } else return false;
            },
            .normal => {},
            else => sh.flow = .normal,
        }
    }
    return true;
}

fn markSeen(a: std.mem.Allocator, seen: *std.StringHashMapUnmanaged(void), key: []const u8) bool {
    if (seen.contains(key)) return false;
    const k = a.dupe(u8, key) catch return false;
    seen.put(a, k, {}) catch {
        a.free(k);
        return false;
    };
    return true;
}

fn appendSegmentArg(a: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    const q = try vars_builtin.shellQuote(a, arg);
    defer a.free(q);
    try out.append(a, ' ');
    try out.appendSlice(a, q);
}

fn setCache(a: std.mem.Allocator, cache: *std.StringHashMapUnmanaged([]u8), key: []const u8, value: []u8) void {
    if (cache.getPtr(key)) |slot| {
        a.free(slot.*);
        slot.* = value;
        return;
    }
    const k = a.dupe(u8, key) catch {
        a.free(value);
        return;
    };
    cache.put(a, k, value) catch {
        a.free(k);
        a.free(value);
    };
}

/// State shared between the editor callbacks during one interactive session.
const Repl = struct {
    sh: *Shell,
    help_cache: complete_mod.HelpCache = .{},
    path_cache: std.StringHashMapUnmanaged(bool) = .empty,
    seg_cache: std.StringHashMapUnmanaged([]u8) = .empty,
    seg_inflight: std.StringHashMapUnmanaged(i32) = .empty,
    seg_spawned: std.StringHashMapUnmanaged(i64) = .empty,
    pending: std.ArrayList(u8) = .empty,
    wake_r: i32 = -1,
    ctx: prompt_mod.Ctx = .{},
    last_ms: u64 = 0,
    ps1: []u8 = &.{},
    rps: []u8 = &.{},
    ps2: []u8 = &.{},
    transient: ?[]u8 = null,
    suggest_buf: []u8 = &.{},

    fn deinit(self: *Repl) void {
        const a = self.sh.allocator;
        if (self.ps1.len > 0) a.free(self.ps1);
        if (self.rps.len > 0) a.free(self.rps);
        if (self.ps2.len > 0) a.free(self.ps2);
        if (self.transient) |t| {
            if (t.len > 0) a.free(t);
        }
        if (self.suggest_buf.len > 0) a.free(self.suggest_buf);
        self.help_cache.deinit(a);
        var it = self.seg_cache.iterator();
        while (it.next()) |kv| {
            a.free(kv.key_ptr.*);
            a.free(kv.value_ptr.*);
        }
        self.seg_cache.deinit(a);
        var iit = self.seg_inflight.keyIterator();
        while (iit.next()) |k| a.free(k.*);
        self.seg_inflight.deinit(a);
        var sit = self.seg_spawned.keyIterator();
        while (sit.next()) |k| a.free(k.*);
        self.seg_spawned.deinit(a);
        var pit = self.path_cache.keyIterator();
        while (pit.next()) |k| a.free(k.*);
        self.path_cache.deinit(a);
        self.pending.deinit(a);
    }

    fn setOwned(self: *Repl, slot: *[]u8, value: []u8) void {
        const a = self.sh.allocator;
        if (slot.len > 0) a.free(slot.*);
        slot.* = value;
    }

    fn clearTransient(self: *Repl) void {
        const a = self.sh.allocator;
        if (self.transient) |t| {
            if (t.len > 0) a.free(t);
        }
        self.transient = null;
    }

    fn clearPathCache(self: *Repl) void {
        const a = self.sh.allocator;
        var it = self.path_cache.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.path_cache.clearRetainingCapacity();
    }

    /// Starts the background parts of the segment prompt (custom `--async`
    /// segments, git dirty state) and computes the synchronous custom ones.
    fn prepareSegments(self: *Repl, wake: i32) void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| self.sh.allocator.free(k.*);
            seen.deinit(self.sh.allocator);
        }
        for (self.sh.prompt.left.items) |*seg| self.prepareSegment(seg, wake, &seen);
        for (self.sh.prompt.right.items) |*seg| self.prepareSegment(seg, wake, &seen);
    }

    fn spawnAsync(self: *Repl, key: []const u8, src: []const u8, wake: i32, timeout_ms: u64, ttl_ms: u64) void {
        const a = self.sh.allocator;
        if (self.seg_inflight.get(key)) |pid| {
            if (sys.pidAlive(pid)) return;
            if (self.seg_inflight.fetchRemove(key)) |kv| a.free(kv.key);
        }
        if (ttl_ms > 0) {
            if (self.seg_spawned.get(key)) |t| {
                const ttl_i: i64 = @intCast(@min(ttl_ms, @as(u64, @intCast(std.math.maxInt(i64)))));
                if (monoMs() - t < ttl_i) return;
            }
        }
        const pid = expand.spawnCapture(self.sh, src, key, wake, timeout_ms) orelse return;
        if (self.seg_inflight.getPtr(key)) |slot| {
            slot.* = pid;
        } else {
            const k = a.dupe(u8, key) catch return;
            self.seg_inflight.put(a, k, pid) catch {
                a.free(k);
                return;
            };
        }
        const now = monoMs();
        if (self.seg_spawned.getPtr(key)) |slot| {
            slot.* = now;
        } else {
            const k = a.dupe(u8, key) catch return;
            self.seg_spawned.put(a, k, now) catch a.free(k);
        }
    }

    fn segmentSource(self: *Repl, seg: *const shell.Segment, cust: *const shell.CustomSegment) ![]u8 {
        const sh = self.sh;
        const a = sh.allocator;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, cust.function);
        const status_arg = try std.fmt.allocPrint(a, "status={d}", .{sh.status});
        defer a.free(status_arg);
        try appendSegmentArg(a, &out, status_arg);
        const duration_arg = try std.fmt.allocPrint(a, "duration_ms={d}", .{self.ctx.duration_ms});
        defer a.free(duration_arg);
        try appendSegmentArg(a, &out, duration_arg);
        for (seg.options.items) |o| {
            if (std.mem.eql(u8, o.key, "color")) continue;
            const arg = try std.fmt.allocPrint(a, "{s}={s}", .{ o.key, o.val });
            defer a.free(arg);
            try appendSegmentArg(a, &out, arg);
        }
        return try out.toOwnedSlice(a);
    }

    fn prepareSegment(self: *Repl, seg: *const shell.Segment, wake: i32, seen: *std.StringHashMapUnmanaged(void)) void {
        const sh = self.sh;
        const a = sh.allocator;
        if (std.mem.eql(u8, seg.name, "git")) {
            if (seg.option("dirty") != null and markSeen(a, seen, "git:dirty")) {
                self.spawnAsync("git:dirty", prompt_mod.git_dirty_cmd, wake, 3000, 0);
            }
            if (seg.option("status") != null and markSeen(a, seen, "git:status")) {
                self.spawnAsync("git:status", prompt_mod.git_status_cmd, wake, 5000, 2000);
            }
            if (seg.option("dirty") != null or seg.option("status") != null) return;
        }
        if (std.mem.eql(u8, seg.name, "python") or std.mem.eql(u8, seg.name, "node") or std.mem.eql(u8, seg.name, "rust")) {
            if (!prompt_mod.markerPresent(sh, seg.name)) return;
            if (std.mem.eql(u8, seg.name, "python")) {
                if (prompt_mod.venvPythonVersion(sh)) |v| {
                    a.free(v);
                    return;
                }
            }
            if (!markSeen(a, seen, seg.name)) return;
            const cmd: []const u8 = if (std.mem.eql(u8, seg.name, "python"))
                prompt_mod.python_version_cmd
            else if (std.mem.eql(u8, seg.name, "node"))
                prompt_mod.node_version_cmd
            else
                prompt_mod.rust_version_cmd;
            self.spawnAsync(seg.name, cmd, wake, 3000, 5000);
            return;
        }
        const cust = sh.prompt.custom.get(seg.name) orelse return;
        const key = prompt_mod.segmentKey(a, seg) catch return;
        defer a.free(key);
        if (!markSeen(a, seen, key)) return;
        const src = self.segmentSource(seg, &cust) catch return;
        defer a.free(src);
        if (cust.is_async) {
            self.spawnAsync(key, src, wake, cust.timeout_ms, cust.ttl_ms);
        } else {
            const res = expand.captureStatus(sh, a, src) catch return;
            if (res.status != 0) {
                a.free(res.text);
                const empty = a.dupe(u8, "") catch return;
                setCache(a, &self.seg_cache, key, empty);
            } else {
                setCache(a, &self.seg_cache, key, res.text);
            }
        }
    }

    /// Reads finished background results: `key US value RS` messages.
    fn collectAsync(self: *Repl) bool {
        const a = self.sh.allocator;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = sys.readSome(self.wake_r, &buf) catch break;
            if (n == 0) break;
            self.pending.appendSlice(a, buf[0..n]) catch break;
        }
        var changed = false;
        while (std.mem.indexOfScalar(u8, self.pending.items, 0x1e)) |end| {
            const msg = self.pending.items[0..end];
            if (std.mem.indexOfScalar(u8, msg, 0x1f)) |sep| {
                const key = msg[0..sep];
                if (self.seg_inflight.fetchRemove(key)) |kv| a.free(kv.key);
                const value = std.mem.trimEnd(u8, msg[sep + 1 ..], "\n");
                if (a.dupe(u8, value) catch null) |v| {
                    const same = if (self.seg_cache.get(key)) |old| std.mem.eql(u8, old, v) else false;
                    if (same) {
                        a.free(v);
                    } else {
                        setCache(a, &self.seg_cache, key, v);
                        changed = true;
                    }
                }
            }
            const consumed = end + 1;
            const rest = self.pending.items.len - consumed;
            std.mem.copyForwards(u8, self.pending.items[0..rest], self.pending.items[consumed..]);
            self.pending.shrinkRetainingCapacity(rest);
        }
        return changed;
    }

    fn computeKnown(self: *Repl, name: []const u8) bool {
        const sh = self.sh;
        const a = sh.allocator;
        if (sh.aliases.contains(name)) return true;
        if (sh.getBuiltin(name) != null) return true;
        if (sh.hasFunction(name)) return true;
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            if (sys.isExecutable(a, name)) return true;
        } else if (sh.findInPath(a, name) catch null) |path| {
            a.free(path);
            return true;
        }
        if (sh.opts.autocd) {
            var expanded: []const u8 = name;
            var owned: ?[]u8 = null;
            defer if (owned) |o| a.free(o);
            const home = sh.getVarSlice("HOME") orelse "";
            if (std.mem.eql(u8, name, "~")) {
                expanded = home;
            } else if (std.mem.startsWith(u8, name, "~/")) {
                owned = std.fmt.allocPrint(a, "{s}/{s}", .{ home, name[2..] }) catch null;
                if (owned) |o| expanded = o;
            }
            if (sys.isDir(a, expanded)) return true;
        }
        return false;
    }

    fn isKnownCommand(self: *Repl, name: []const u8) bool {
        if (self.path_cache.get(name)) |v| return v;
        const known = self.computeKnown(name);
        const a = self.sh.allocator;
        const key = a.dupe(u8, name) catch return known;
        self.path_cache.put(a, key, known) catch {
            a.free(key);
            return known;
        };
        return known;
    }

    fn isCompleteFn(ctx: *anyopaque, text: []const u8) bool {
        const self: *Repl = @ptrCast(@alignCast(ctx));
        const a = self.sh.allocator;
        const src = std.fmt.allocPrint(a, "{s}\n", .{text}) catch return false;
        defer a.free(src);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var p = parser.Parser.init(a, arena.allocator(), src) catch return false;
        defer p.deinit();
        p.setAliases(&self.sh.aliases);
        p.setFeatures(self.sh.opts.features());
        if (p.parseAll()) |_| {
            return true;
        } else |e| {
            return e != error.SyntaxError or !p.diag.incomplete;
        }
    }

    const KnownCtx = struct {
        repl: *Repl,

        fn call(ctx: *anyopaque, name: []const u8) bool {
            const self: *KnownCtx = @ptrCast(@alignCast(ctx));
            return self.repl.isKnownCommand(name);
        }
    };

    fn highlightFn(ctx: *anyopaque, allocator: std.mem.Allocator, text: []const u8) anyerror![]editor_mod.Role {
        const self: *Repl = @ptrCast(@alignCast(ctx));
        var known_ctx = KnownCtx{ .repl = self };
        return highlight_mod.highlightWith(allocator, text, .{ .ctx = &known_ctx, .call = KnownCtx.call }, self.sh.opts.features());
    }

    fn suggestFn(ctx: *anyopaque, text: []const u8) ?[]const u8 {
        const self: *Repl = @ptrCast(@alignCast(ctx));
        const h = if (self.sh.history) |*hh| hh else return null;
        const a = self.sh.allocator;
        const cwd = self.sh.getVarSlice("PWD") orelse "";
        const res = h.suggest(a, text, cwd) catch return null;
        const r = res orelse return null;
        if (self.suggest_buf.len > 0) a.free(self.suggest_buf);
        self.suggest_buf = r;
        return r;
    }

    fn refreshFn(ctx: *anyopaque, allocator: std.mem.Allocator) ?editor_mod.RefreshResult {
        const self: *Repl = @ptrCast(@alignCast(ctx));
        if (!self.collectAsync()) return null;
        const sh = self.sh;
        const left = if (sh.prompt.left.items.len == 0)
            (allocator.dupe(u8, self.ps1) catch return null)
        else
            (prompt_mod.renderSegments(sh, sh.prompt.left.items, &self.seg_cache, self.ctx, true) catch return null);
        const right = prompt_mod.renderSegments(sh, sh.prompt.right.items, &self.seg_cache, self.ctx, false) catch {
            allocator.free(left);
            return null;
        };
        return .{ .prompt = left, .right = right };
    }

    fn completeFn(ctx: *anyopaque, allocator: std.mem.Allocator, text: []const u8, cursor: usize) ?editor_mod.Completion {
        const self: *Repl = @ptrCast(@alignCast(ctx));
        return complete_mod.complete(allocator, self.sh, &self.help_cache, text, cursor) catch null;
    }
};

/// The interactive loop on a terminal, with the line editor.
fn runEditor(sh: *Shell) void {
    const a = sh.allocator;
    var repl = Repl{ .sh = sh };
    defer repl.deinit();

    openHistory(sh);

    // One pipe for every background prompt helper; its read end wakes the
    // editor so it can redraw the prompt with the new results.
    const wake = sys.pipe() catch sys.PipeFds{ .r = -1, .w = -1 };
    if (wake.r >= 0) sys.setNonblocking(wake.r);
    defer if (wake.r >= 0) sys.close(wake.r);
    defer if (wake.w >= 0) sys.close(wake.w);
    repl.wake_r = wake.r;

    var editor = editor_mod.Editor.init(a, 0, 2);
    defer editor.deinit();

    var warned = false;
    while (true) {
        if (sh.history) |*h| h.sync();
        jobs.notifyJobs(sh);
        traps.runPendingTraps(sh);
        if (sh.flow == .exit) return;
        loadPendingCompletions(sh);

        repl.ctx = .{ .duration_ms = repl.last_ms };
        const segmented = !sh.opts.posix and
            !(sh.prompt.left.items.len == 0 and sh.prompt.right.items.len == 0);
        if (segmented and wake.w >= 0) repl.prepareSegments(wake.w);

        const ps1: []u8 = if (segmented and sh.prompt.left.items.len > 0)
            prompt_mod.renderSegments(sh, sh.prompt.left.items, &repl.seg_cache, repl.ctx, true) catch a.dupe(u8, "") catch @as([]u8, &.{})
        else
            prompt_mod.render(sh, "PS1") catch a.dupe(u8, "") catch @as([]u8, &.{});
        repl.setOwned(&repl.ps1, ps1);

        const rps: []u8 = if (segmented)
            prompt_mod.renderSegments(sh, sh.prompt.right.items, &repl.seg_cache, repl.ctx, false) catch a.dupe(u8, "") catch @as([]u8, &.{})
        else
            a.dupe(u8, "") catch &.{};
        repl.setOwned(&repl.rps, rps);

        repl.clearTransient();
        if (sh.prompt.transient) |t| {
            if (!sh.opts.posix) repl.transient = prompt_mod.renderText(sh, t) catch null;
        }

        const ps2 = prompt_mod.render(sh, "PS2") catch a.dupe(u8, "") catch @as([]u8, &.{});
        repl.setOwned(&repl.ps2, ps2);

        var theme = style.Theme.init(a, &sh.colors) catch {
            runStream(sh, 0, true);
            return;
        };
        defer theme.deinit();
        repl.clearPathCache();

        const req = editor_mod.Request{
            .prompt = repl.ps1,
            .continuation = repl.ps2,
            .is_complete = .{ .ctx = &repl, .call = Repl.isCompleteFn },
            .highlight = if (sh.opts.highlight) editor_mod.HighlightFn{ .ctx = &repl, .call = Repl.highlightFn } else null,
            .theme = &theme,
            .history = if (sh.history) |*h| h.commandList() else &.{},
            .suggest = if (sh.opts.suggest) editor_mod.SuggestFn{ .ctx = &repl, .call = Repl.suggestFn } else null,
            .right_prompt = repl.rps,
            .transient = repl.transient,
            .wake_fd = if (segmented) wake.r else -1,
            .refresh = if (segmented) editor_mod.RefreshFn{ .ctx = &repl, .call = Repl.refreshFn } else null,
            .complete = editor_mod.CompleteFn{ .ctx = &repl, .call = Repl.completeFn },
            .vi = sh.opts.vi,
        };

        const result = editor.read(&req) catch {
            // The terminal refused raw mode: fall back to plain lines.
            runStream(sh, 0, true);
            return;
        };
        switch (result) {
            .line => |line| {
                defer a.free(line);
                const res = expandHistory(sh, line);
                const cmd = switch (res) {
                    .unchanged => line,
                    .expanded => |s| blk: {
                        sys.writeAll(2, s) catch {};
                        sys.writeAll(2, "\n") catch {};
                        break :blk s;
                    },
                    .not_found => |tok| {
                        sh.errPrint("{s}: event not found", .{tok});
                        sh.status = 1;
                        continue;
                    },
                };
                defer switch (res) {
                    .expanded => |s| a.free(s),
                    else => {},
                };
                const cwd = a.dupe(u8, sh.getVarSlice("PWD") orelse "") catch &.{};
                defer if (cwd.len > 0) a.free(cwd);
                const started = monoMs();
                const go_on = runLine(sh, cmd, &warned);
                repl.last_ms = @intCast(@max(monoMs() - started, 0));
                recordHistory(sh, cmd, cwd, started);
                if (!go_on) return;
            },
            .interrupted => sh.status = 130,
            .eof => {
                if (warnStopped(sh, &warned)) continue;
                return;
            },
        }
    }
}

fn runStream(sh: *Shell, fd: i32, interactive: bool) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sh.allocator);
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(sh.allocator);
    var warned = false;

    while (true) {
        if (interactive and partial.items.len == 0) {
            jobs.notifyJobs(sh);
            const ps_name: []const u8 = if (buf.items.len == 0) "PS1" else "PS2";
            const raw_ps = sh.getVarSlice(ps_name) orelse if (buf.items.len == 0) "$ " else "> ";
            const rendered = sh.expandPrompt(sh.allocator, raw_ps) catch null;
            if (rendered) |r| {
                defer sh.allocator.free(r);
                sys.writeAll(2, r) catch {};
            } else {
                sys.writeAll(2, raw_ps) catch {};
            }
        }
        switch (readLineFd(sh.allocator, fd, &partial)) {
            .intr => {
                if (interactive and !traps.hasTrap(sh, @backingInt(std.c.SIG.INT)) and sys.takeSig(@backingInt(std.c.SIG.INT))) {
                    sys.writeAll(2, "\n") catch {};
                    buf.clearRetainingCapacity();
                    partial.clearRetainingCapacity();
                }
                traps.runPendingTraps(sh);
                if (sh.flow == .exit) return;
                continue;
            },
            .eof => {
                if (interactive and buf.items.len == 0 and warnStopped(sh, &warned)) continue;
                if (buf.items.len > 0) {
                    var arena = std.heap.ArenaAllocator.init(sh.allocator);
                    defer arena.deinit();
                    var p = parser.Parser.init(sh.allocator, arena.allocator(), buf.items) catch break;
                    defer p.deinit();
                    _ = p.parseAll() catch |e| {
                        if (e == error.SyntaxError) {
                            sh.lineno = p.lineOf(p.diag.pos);
                            sh.errPrint("syntax error: {s}", .{p.diag.message});
                            sh.status = 2;
                        }
                    };
                }
                break;
            },
            .line => {},
        }

        switch (expandHistory(sh, partial.items)) {
            .unchanged => {},
            .expanded => |s| {
                defer sh.allocator.free(s);
                sys.writeAll(2, s) catch {};
                sys.writeAll(2, "\n") catch {};
                partial.clearRetainingCapacity();
                partial.appendSlice(sh.allocator, s) catch break;
            },
            .not_found => |tok| {
                sh.errPrint("{s}: event not found", .{tok});
                sh.status = 1;
                buf.clearRetainingCapacity();
                partial.clearRetainingCapacity();
                continue;
            },
        }

        if (sh.opts.verbose) sys.writeAll(2, partial.items) catch {};
        buf.appendSlice(sh.allocator, partial.items) catch break;
        partial.clearRetainingCapacity();

        var arena = std.heap.ArenaAllocator.init(sh.allocator);
        defer arena.deinit();
        var p = parser.Parser.init(sh.allocator, arena.allocator(), buf.items) catch break;
        defer p.deinit();
        p.setAliases(&sh.aliases);
        p.setFeatures(sh.opts.features());

        var progs: std.ArrayList(ast.Program) = .empty;
        defer progs.deinit(sh.allocator);
        var incomplete = false;
        var fatal_syntax = false;
        while (true) {
            const maybe_prog = p.nextCommand() catch |e| {
                if (e == error.SyntaxError) {
                    if (p.diag.incomplete) {
                        incomplete = true;
                        break;
                    }
                    sh.errPrint("syntax error: {s}", .{p.diag.message});
                    sh.status = 2;
                    if (!interactive) {
                        sh.flow = .exit;
                        sh.exit_status = 2;
                        fatal_syntax = true;
                        break;
                    }
                    progs.clearRetainingCapacity();
                    buf.clearRetainingCapacity();
                    break;
                }
                break;
            };
            const prog = maybe_prog orelse break;
            progs.append(sh.allocator, prog) catch break;
        }
        if (fatal_syntax) return;
        if (incomplete) continue;

        sh.setCurrentLine(std.mem.trimEnd(u8, buf.items, "\r\n"));
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, sh.current_line, " \t"), "exit")) {
            warned = false;
        }
        buf.clearRetainingCapacity();

        for (progs.items) |prog| {
            if (sh.opts.noexec and !interactive) continue;
            _ = exec.runProgram(sh, prog);
            switch (sh.flow) {
                .exit => {
                    if (interactive and warnStopped(sh, &warned)) {
                        sh.flow = .normal;
                    } else return;
                },
                .normal => {},
                else => sh.flow = .normal,
            }
        }
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(allocator);
    var args_it = std.process.Args.Iterator.init(init.args);
    while (args_it.next()) |arg| {
        try argv_list.append(allocator, arg);
    }
    const argv = argv_list.items;

    var sh = try Shell.init(allocator);
    defer sh.deinit();
    try sh.initEnv();
    try builtins.register(&sh);

    // Record /proc/self/exe for ENOEXEC fallback.
    var exe_buf: [4096]u8 = undefined;
    const rl = std.os.linux.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    if (std.os.linux.errno(rl) == .SUCCESS) {
        sh.exe_path = allocator.dupe(u8, exe_buf[0..rl]) catch &.{};
    }

    const argv0 = if (argv.len > 0) argv[0] else "flesh";
    try sh.setArg0(argv0);

    const base_name = std.fs.path.basename(argv0);
    const bare_name = if (base_name.len > 0 and base_name[0] == '-') base_name[1..] else base_name;
    if (std.mem.eql(u8, bare_name, "sh")) {
        sh.opts.posix = true;
    }

    var parsed = parseArgs(&sh, argv) catch {
        sys.exitNow(2);
    };
    if (base_name.len > 0 and base_name[0] == '-') {
        parsed.login = true;
    }

    const interactive = parsed.interactive or
        (parsed.command == null and parsed.script == null and sys.isattyFd(0) and sys.isattyFd(2));
    sh.opts.interactive = interactive;
    sh.report_lines = !interactive;

    if (interactive) {
        sys.catchSignal(@backingInt(std.c.SIG.INT));
        sys.ignoreSignal(@backingInt(std.c.SIG.QUIT));
        sys.ignoreSignal(@backingInt(std.c.SIG.TERM));
        jobs.initJobControl(&sh);
        sys.catchSignal(@backingInt(std.c.SIG.WINCH));
    }

    startup.run(&sh, parsed.login, parsed.norc, parsed.rcfile);

    if (parsed.command) |cmd_str| {
        if (parsed.rest.len > 0) {
            try sh.setArg0(parsed.rest[0]);
            for (parsed.rest[1..]) |p| {
                try sh.positional.append(allocator, try allocator.dupe(u8, p));
            }
        }
        sh.setCurrentLine(cmd_str);
        _ = sh.runSource(cmd_str);
    } else if (parsed.script) |script_path| {
        try sh.setArg0(script_path);
        for (parsed.rest) |p| {
            try sh.positional.append(allocator, try allocator.dupe(u8, p));
        }
        const fd = sys.openPath(allocator, script_path, .{ .ACCMODE = .RDONLY }) catch {
            sh.errPrint("cannot open {s}: {s}", .{ script_path, sys.strerrorSlice(sys.errnoCode()) });
            sys.exitNow(127);
        };
        const src = blk: {
            defer sys.close(fd);
            break :blk sys.readToEnd(allocator, fd) catch {
                sh.errPrint("cannot read {s}", .{script_path});
                sys.exitNow(127);
            };
        };
        defer allocator.free(src);
        sh.setCurrentLine(src);
        _ = sh.runSource(src);
    } else {
        for (parsed.rest) |p| {
            try sh.positional.append(allocator, try allocator.dupe(u8, p));
        }
        if (interactive and sys.isattyFd(0) and sys.isattyFd(2)) {
            runEditor(&sh);
        } else {
            runStream(&sh, 0, interactive);
        }
    }

    traps.runExitTrap(&sh);
    sys.exitNow(sh.finalStatus());
}

test "syntax error points at the token" {
    const a = std.testing.allocator;
    const out = try prettySyntaxError(a, "echo a\nfoo; fi bar\n", 12, "unexpected 'fi'", false);
    defer a.free(out);
    try std.testing.expectEqualStrings(
        "flesh: syntax error: unexpected 'fi'\n  |\n2 | foo; fi bar\n  |      ^^\n",
        out,
    );
}

test {
    _ = @import("arith.zig");
    _ = @import("ast.zig");
    _ = @import("bash.zig");
    _ = @import("complete.zig");
    _ = @import("crc.zig");
    _ = @import("dump.zig");
    _ = @import("editor.zig");
    _ = @import("exec.zig");
    _ = @import("expand.zig");
    _ = @import("highlight.zig");
    _ = @import("history.zig");
    _ = @import("jobs.zig");
    _ = @import("keys.zig");
    _ = @import("parser.zig");
    _ = @import("pattern.zig");
    _ = @import("prompt.zig");
    _ = @import("redirect.zig");
    _ = @import("regex.zig");
    _ = @import("shell.zig");
    _ = @import("startup.zig");
    _ = @import("style.zig");
    _ = @import("sys.zig");
    _ = @import("term.zig");
    _ = @import("traps.zig");
    _ = @import("width.zig");
    _ = @import("builtins/control.zig");
    _ = @import("builtins/declare.zig");
    _ = @import("builtins/fs.zig");
    _ = @import("builtins/history.zig");
    _ = @import("builtins/io.zig");
    _ = @import("builtins/jobs.zig");
    _ = @import("builtins/misc.zig");
    _ = @import("builtins/opts.zig");
    _ = @import("builtins/prompt.zig");
    _ = @import("builtins/registry.zig");
    _ = @import("builtins/test.zig");
    _ = @import("builtins/trap.zig");
    _ = @import("builtins/vars.zig");
}
