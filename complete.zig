//! Tab completion: determines what is being completed at the cursor
//! (variable, redirect target, command, programmable spec, --help option, or file)
//! and returns properly quoted candidates.

const std = @import("std");
const ast = @import("ast.zig");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const editor_mod = @import("editor.zig");
const comp_builtin = @import("builtins/complete.zig");
const pattern = @import("pattern.zig");

const Shell = shell_mod.Shell;
const Candidate = editor_mod.Candidate;
const Completion = editor_mod.Completion;

extern "c" fn alarm(seconds: c_uint) c_uint;

const command_keywords = [_][]const u8{
    "if", "then", "else", "elif", "do", "while", "until", "!", "{", "time",
};

const precommands = [_][]const u8{
    "sudo", "doas", "env", "exec", "command", "nohup", "nice", "xargs", "elev", "watch", "builtin",
};

const Word = struct {
    start: usize,
    value: std.ArrayList(u8) = .empty,

    fn deinit(self: *Word, allocator: std.mem.Allocator) void {
        self.value.deinit(allocator);
    }
};

const Line = struct {
    words: std.ArrayList(Word) = .empty,
    current: Word = .{ .start = 0 },
    quote: ?u8 = null,
    after_redirect: bool = false,

    fn deinit(self: *Line, allocator: std.mem.Allocator) void {
        for (self.words.items) |*w| w.deinit(allocator);
        self.words.deinit(allocator);
        self.current.deinit(allocator);
    }
};

fn containsWord(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

fn appendCp(allocator: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var enc: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &enc) catch 0;
    try out.appendSlice(allocator, enc[0..n]);
}

fn analyze(allocator: std.mem.Allocator, chars: []const u21) !Line {
    var words: std.ArrayList(Word) = .empty;
    errdefer {
        for (words.items) |*w| w.deinit(allocator);
        words.deinit(allocator);
    }
    var cur: ?Word = null;
    errdefer if (cur) |*w| w.deinit(allocator);

    var quote: ?u8 = null;
    var after_redirect = false;
    var last_was_redirect = false;
    var i: usize = 0;

    while (i < chars.len) {
        const c = chars[i];
        if (quote) |q| {
            if (q == '\'') {
                if (c == '\'') {
                    quote = null;
                } else {
                    try appendCp(allocator, &cur.?.value, c);
                }
            } else {
                if (c == '"') {
                    quote = null;
                } else if (c == '\\' and i + 1 < chars.len and (chars[i + 1] == '$' or chars[i + 1] == '`' or chars[i + 1] == '"' or chars[i + 1] == '\\')) {
                    i += 1;
                    try appendCp(allocator, &cur.?.value, chars[i]);
                } else {
                    try appendCp(allocator, &cur.?.value, c);
                }
            }
        } else {
            switch (c) {
                ' ', '\t' => {
                    if (cur) |w| {
                        try words.append(allocator, w);
                        cur = null;
                        after_redirect = last_was_redirect;
                        last_was_redirect = false;
                    }
                },
                ';', '&', '|', '(', ')', '\n', '`' => {
                    if (cur) |*w| w.deinit(allocator);
                    cur = null;
                    for (words.items) |*w| w.deinit(allocator);
                    words.clearRetainingCapacity();
                    last_was_redirect = false;
                    after_redirect = false;
                },
                '<', '>' => {
                    if (cur) |*w| {
                        var all_digits = true;
                        for (w.value.items) |b| {
                            if (!std.ascii.isDigit(b)) {
                                all_digits = false;
                                break;
                            }
                        }
                        if (all_digits) {
                            w.deinit(allocator);
                            cur = null;
                        } else {
                            try words.append(allocator, w.*);
                            cur = null;
                            after_redirect = last_was_redirect;
                            last_was_redirect = false;
                        }
                    }
                    last_was_redirect = true;
                },
                '\'', '"' => {
                    if (cur == null) cur = .{ .start = i };
                    quote = @intCast(c);
                },
                '\\' => {
                    if (cur == null) cur = .{ .start = i };
                    if (i + 1 < chars.len) {
                        i += 1;
                        try appendCp(allocator, &cur.?.value, chars[i]);
                    }
                },
                else => {
                    if (c == '$' and i + 1 < chars.len and chars[i + 1] == '(') {
                        if (cur) |*w| w.deinit(allocator);
                        cur = null;
                        for (words.items) |*w| w.deinit(allocator);
                        words.clearRetainingCapacity();
                        i += 2;
                        continue;
                    }
                    if (cur == null) cur = .{ .start = i };
                    try appendCp(allocator, &cur.?.value, c);
                },
            }
        }
        i += 1;
    }

    after_redirect = last_was_redirect;
    const current: Word = cur orelse .{ .start = chars.len };
    return .{
        .words = words,
        .current = current,
        .quote = quote,
        .after_redirect = after_redirect,
    };
}

fn isAssignment(w: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    return ast.isName(w[0..eq]);
}

fn escape(allocator: std.mem.Allocator, s: []const u8, quote: ?u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (quote) |q| {
        if (q == '\'') {
            for (s) |b| {
                if (b == '\'') {
                    try out.appendSlice(allocator, "'\\''");
                } else {
                    try out.append(allocator, b);
                }
            }
        } else {
            for (s) |b| {
                if (b == '"' or b == '$' or b == '`' or b == '\\') try out.append(allocator, '\\');
                try out.append(allocator, b);
            }
        }
    } else {
        for (s) |b| {
            const special = switch (b) {
                ' ', '\t', '\n', '\'', '"', '\\', '$', '`', '&', '|', ';', '<', '>', '(', ')', '*', '?', '[', ']', '#', '!', '{', '}' => true,
                else => false,
            };
            if (special) try out.append(allocator, '\\');
            try out.append(allocator, b);
        }
    }
    return try out.toOwnedSlice(allocator);
}

const HelpOpt = struct {
    opt: []u8,
    desc: []u8,

    fn deinit(self: *HelpOpt, allocator: std.mem.Allocator) void {
        allocator.free(self.opt);
        allocator.free(self.desc);
    }
};

pub const HelpCache = struct {
    map: std.StringHashMapUnmanaged(std.ArrayList(HelpOpt)) = .empty,

    pub fn deinit(self: *HelpCache, allocator: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            for (e.value_ptr.items) |*o| o.deinit(allocator);
            e.value_ptr.deinit(allocator);
        }
        self.map.deinit(allocator);
    }

    fn getOrLoad(self: *HelpCache, allocator: std.mem.Allocator, sh: *const Shell, path: []const u8, name: []const u8) ![]const HelpOpt {
        if (self.map.getPtr(path)) |list| return list.items;
        const text = runHelp(allocator, sh, path, name);
        defer allocator.free(text);
        var opts = try parseHelp(allocator, text);
        errdefer {
            for (opts.items) |*o| o.deinit(allocator);
            opts.deinit(allocator);
        }
        const key = try allocator.dupe(u8, path);
        errdefer allocator.free(key);
        try self.map.put(allocator, key, opts);
        return self.map.getPtr(key).?.items;
    }
};

fn runHelp(allocator: std.mem.Allocator, sh: *const Shell, path: []const u8, name: []const u8) []u8 {
    const fds = sys.pipe() catch return allocator.dupe(u8, "") catch &.{};
    const pid = sys.fork() catch {
        sys.close(fds.r);
        sys.close(fds.w);
        return allocator.dupe(u8, "") catch &.{};
    };
    if (pid == 0) {
        _ = alarm(1);
        if (sys.openPath(allocator, "/dev/null", .{ .ACCMODE = .RDONLY })) |null_fd| {
            _ = sys.dup2(null_fd, 0) catch {};
            if (null_fd > 2) sys.close(null_fd);
        } else |_| {}
        _ = sys.dup2(fds.w, 1) catch {};
        _ = sys.dup2(fds.w, 2) catch {};
        sys.close(fds.r);
        sys.close(fds.w);
        const env = sh.buildEnvironment(allocator, &.{}) catch &.{};
        const argv = [_][]const u8{ name, "--help" };
        _ = sys.execve(allocator, path, &argv, env);
        sys.exitNow(127);
    }
    sys.close(fds.w);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 256 * 1024) {
        const n = sys.readSome(fds.r, &buf) catch break;
        if (n == 0) break;
        const room = (256 * 1024) - out.items.len;
        out.appendSlice(allocator, buf[0..@min(n, room)]) catch break;
    }
    sys.close(fds.r);
    _ = sys.waitPid(pid);
    return out.toOwnedSlice(allocator) catch &.{};
}

fn parseHelp(allocator: std.mem.Allocator, text: []const u8) !std.ArrayList(HelpOpt) {
    var out: std.ArrayList(HelpOpt) = .empty;
    errdefer {
        for (out.items) |*o| o.deinit(allocator);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const t = std.mem.trimStart(u8, line, " \t");
        if (t.len == 0 or t[0] != '-') continue;

        var spec = t;
        var desc: []const u8 = "";
        if (std.mem.indexOf(u8, t, "  ")) |idx| {
            spec = t[0..idx];
            desc = std.mem.trim(u8, t[idx..], " \t");
        } else if (std.mem.indexOfScalar(u8, t, '\t')) |idx| {
            spec = t[0..idx];
            desc = std.mem.trim(u8, t[idx..], " \t");
        }

        var ti: usize = 0;
        while (ti < spec.len) {
            while (ti < spec.len and (spec[ti] == ',' or spec[ti] == ' ' or spec[ti] == '\t')) : (ti += 1) {}
            const tstart = ti;
            while (ti < spec.len and spec[ti] != ',' and spec[ti] != ' ' and spec[ti] != '\t') : (ti += 1) {}
            const tok = spec[tstart..ti];
            if (tok.len < 2 or tok[0] != '-' or std.mem.eql(u8, tok, "--")) continue;

            var nlen: usize = 0;
            while (nlen < tok.len and (std.ascii.isAlphanumeric(tok[nlen]) or tok[nlen] == '-' or tok[nlen] == '_')) : (nlen += 1) {}
            const name = tok[0..nlen];
            if (name.len < 2) continue;
            const check_idx: usize = if (std.mem.startsWith(u8, name, "--")) 2 else 1;
            if (check_idx >= name.len or !std.ascii.isAlphanumeric(name[check_idx])) continue;

            const takes_val = nlen < tok.len and tok[nlen] == '=';
            const opt = if (takes_val)
                try std.fmt.allocPrint(allocator, "{s}=", .{name})
            else
                try allocator.dupe(u8, name);

            var dup = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing.opt, opt)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                allocator.free(opt);
                continue;
            }
            const desc_len = @min(desc.len, 70);
            const desc_copy = try allocator.dupe(u8, desc[0..desc_len]);
            errdefer allocator.free(desc_copy);
            try out.append(allocator, .{ .opt = opt, .desc = desc_copy });
        }
    }
    return out;
}

fn candidateLessThan(_: void, a: Candidate, b: Candidate) bool {
    return std.mem.order(u8, a.display, b.display) == .lt;
}

fn stringLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn fileCandidates(allocator: std.mem.Allocator, sh: *const Shell, chars: []const u21, line: *const Line, executables_only: bool) !Completion {
    const value = line.current.value.items;
    var raw_slash: ?usize = null;
    var k = chars.len;
    while (k > line.current.start) {
        k -= 1;
        if (chars[k] == '/') {
            raw_slash = k + 1;
            break;
        }
    }
    const start: usize = raw_slash orelse blk: {
        const skip_q: usize = if (line.quote != null and line.current.start < chars.len and
            (chars[line.current.start] == '\'' or chars[line.current.start] == '"')) 1 else 0;
        break :blk line.current.start + skip_q;
    };

    const found = try comp_builtin.paths(sh, allocator, value, false);
    defer {
        for (found) |s| allocator.free(s);
        allocator.free(found);
    }

    var items: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    for (found) |shown| {
        const name = if (std.mem.lastIndexOfScalar(u8, shown, '/')) |s| shown[s + 1 ..] else shown;
        const dir = comp_builtin.isDirShown(sh, allocator, shown);
        if (executables_only and !dir) {
            var real_owned: ?[]u8 = null;
            defer if (real_owned) |r| allocator.free(r);
            const real: []const u8 = if (shown.len > 0 and shown[0] == '~') blk: {
                real_owned = try std.fmt.allocPrint(allocator, "{s}{s}", .{ sh.getVarSlice("HOME") orelse "", shown[1..] });
                break :blk real_owned.?;
            } else shown;
            if (!sys.isExecutable(allocator, real)) continue;
        }
        const suffix = if (dir)
            try allocator.dupe(u8, "/")
        else if (line.quote) |q|
            try std.fmt.allocPrint(allocator, "{c} ", .{q})
        else
            try allocator.dupe(u8, " ");
        errdefer allocator.free(suffix);

        const display = if (dir)
            try std.fmt.allocPrint(allocator, "{s}/", .{name})
        else
            try allocator.dupe(u8, name);
        errdefer allocator.free(display);

        const ins = try escape(allocator, name, line.quote);
        errdefer allocator.free(ins);

        const desc = try allocator.dupe(u8, "");
        try items.append(allocator, .{ .insert = ins, .suffix = suffix, .display = display, .desc = desc });
    }
    std.mem.sort(Candidate, items.items, {}, candidateLessThan);
    return .{ .start = start, .items = items };
}

pub fn complete(
    allocator: std.mem.Allocator,
    sh: *Shell,
    help_cache: *HelpCache,
    text: []const u8,
    cursor: usize,
) !?Completion {
    var all: std.ArrayList(u21) = .empty;
    defer all.deinit(allocator);
    var ti: usize = 0;
    while (ti < text.len) {
        const step = std.unicode.utf8ByteSequenceLength(text[ti]) catch 1;
        const end = @min(ti + step, text.len);
        const cp: u21 = if (end - ti == step)
            (std.unicode.utf8Decode(text[ti..end]) catch 0xfffd)
        else
            0xfffd;
        try all.append(allocator, cp);
        ti = end;
    }
    const chars = all.items[0..@min(cursor, all.items.len)];
    var line = try analyze(allocator, chars);
    defer line.deinit(allocator);

    const word = line.current.value.items;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    for (chars[line.current.start..]) |cp| try appendCp(allocator, &raw, cp);

    // $NAME and ${NAME
    if (line.quote != @as(?u8, '\'')) {
        if (std.mem.lastIndexOfScalar(u8, raw.items, '$')) |d| {
            const after = raw.items[d + 1 ..];
            const braced = after.len > 0 and after[0] == '{';
            const name = if (braced) after[1..] else after;
            var valid = true;
            for (name) |b| {
                if (b != '_' and !std.ascii.isAlphanumeric(b)) {
                    valid = false;
                    break;
                }
            }
            if (valid) {
                var prefix_chars: usize = 0;
                var pi: usize = 0;
                while (pi < d + 1) {
                    const stp = std.unicode.utf8ByteSequenceLength(raw.items[pi]) catch 1;
                    pi = @min(pi + stp, d + 1);
                    prefix_chars += 1;
                }
                const start = line.current.start + prefix_chars + @as(usize, if (braced) 1 else 0);
                const vars = try comp_builtin.actionWords(sh, allocator, "variable", name);
                defer {
                    for (vars) |v| allocator.free(v);
                    allocator.free(vars);
                }
                std.mem.sort([]u8, vars, {}, stringLessThan);
                var items: std.ArrayList(Candidate) = .empty;
                errdefer {
                    for (items.items) |*item| item.deinit(allocator);
                    items.deinit(allocator);
                }
                var prev_k: ?[]const u8 = null;
                for (vars) |k| {
                    if (prev_k) |pk| if (std.mem.eql(u8, pk, k)) continue;
                    prev_k = k;
                    try items.append(allocator, .{
                        .insert = try allocator.dupe(u8, k),
                        .suffix = try allocator.dupe(u8, if (braced) "}" else ""),
                        .display = try allocator.dupe(u8, k),
                        .desc = try allocator.dupe(u8, ""),
                    });
                }
                return .{ .start = start, .items = items };
            }
        }
    }

    if (line.after_redirect) {
        return try fileCandidates(allocator, sh, chars, &line, false);
    }

    var cmd_word: ?*const Word = null;
    var args: std.ArrayList(*const Word) = .empty;
    defer args.deinit(allocator);
    var precommand = false;
    for (line.words.items) |*w| {
        if (cmd_word == null) {
            if (isAssignment(w.value.items) or containsWord(&command_keywords, w.value.items)) continue;
            if (containsWord(&precommands, w.value.items)) {
                precommand = true;
                continue;
            }
            if (precommand and w.value.items.len > 0 and w.value.items[0] == '-') continue;
            cmd_word = w;
        } else {
            try args.append(allocator, w);
        }
    }

    if (cmd_word == null) {
        if (isAssignment(word)) {
            return try fileCandidates(allocator, sh, chars, &line, false);
        }
        if (std.mem.indexOfScalar(u8, word, '/') != null) {
            return try fileCandidates(allocator, sh, chars, &line, true);
        }
        const names = try comp_builtin.actionWords(sh, allocator, "command", word);
        defer {
            for (names) |n| allocator.free(n);
            allocator.free(names);
        }
        std.mem.sort([]u8, names, {}, stringLessThan);
        var items: std.ArrayList(Candidate) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(allocator);
            items.deinit(allocator);
        }
        var prev_n: ?[]const u8 = null;
        for (names) |n| {
            if (prev_n) |pn| if (std.mem.eql(u8, pn, n)) continue;
            prev_n = n;
            const esc = try escape(allocator, n, line.quote);
            defer allocator.free(esc);
            const ins = if (line.quote) |q|
                try std.fmt.allocPrint(allocator, "{c}{s}", .{ q, esc })
            else
                try allocator.dupe(u8, esc);
            const suf = if (line.quote) |q|
                try std.fmt.allocPrint(allocator, "{c} ", .{q})
            else
                try allocator.dupe(u8, " ");
            try items.append(allocator, .{
                .insert = ins,
                .suffix = suf,
                .display = try allocator.dupe(u8, n),
                .desc = try allocator.dupe(u8, ""),
            });
        }
        return .{ .start = line.current.start, .items = items };
    }

    const cmd = cmd_word.?;
    const name = if (std.mem.lastIndexOfScalar(u8, cmd.value.items, '/')) |s|
        cmd.value.items[s + 1 ..]
    else
        cmd.value.items;

    const spec_ptr = sh.completions.getPtr(name) orelse sh.completions.getPtr("_default");
    if (spec_ptr) |sp| {
        var spec_copy = try comp_builtin.cloneCompSpec(allocator, sp);
        defer spec_copy.deinit(allocator);

        const prev = if (args.items.len > 0) args.items[args.items.len - 1].value.items else cmd.value.items;
        var all_words: std.ArrayList([]const u8) = .empty;
        defer all_words.deinit(allocator);
        try all_words.append(allocator, cmd.value.items);
        for (args.items) |aw| try all_words.append(allocator, aw.value.items);
        try all_words.append(allocator, word);

        const ctx = comp_builtin.Context{
            .line = text,
            .point = cursor,
            .cword = args.items.len + 1,
            .command = name,
            .word = word,
            .prev = prev,
            .words = all_words.items,
        };
        const found = try comp_builtin.generate(sh, allocator, &spec_copy, word, &ctx);
        defer {
            for (found) |f| allocator.free(f);
            allocator.free(found);
        }

        var filenames = false;
        var nospace = false;
        for (spec_copy.options.items) |o| {
            if (std.mem.eql(u8, o, "filenames")) filenames = true;
            if (std.mem.eql(u8, o, "nospace")) nospace = true;
        }
        for (spec_copy.actions.items) |act| {
            if (std.mem.eql(u8, act, "file") or std.mem.eql(u8, act, "directory")) filenames = true;
        }

        var items: std.ArrayList(Candidate) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(allocator);
            items.deinit(allocator);
        }
        for (found) |cand| {
            const dir = filenames and comp_builtin.isDirShown(sh, allocator, cand);
            const suf = if (dir)
                try allocator.dupe(u8, "/")
            else if (nospace)
                try allocator.dupe(u8, "")
            else if (line.quote) |q|
                try std.fmt.allocPrint(allocator, "{c} ", .{q})
            else
                try allocator.dupe(u8, " ");
            const disp_slice = if (filenames) blk: {
                const trimmed = std.mem.trimEnd(u8, cand, "/");
                break :blk if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |s| trimmed[s + 1 ..] else trimmed;
            } else cand;
            const esc = try escape(allocator, cand, line.quote);
            defer allocator.free(esc);
            const ins = if (line.quote) |q|
                try std.fmt.allocPrint(allocator, "{c}{s}", .{ q, esc })
            else
                try allocator.dupe(u8, esc);
            try items.append(allocator, .{
                .insert = ins,
                .suffix = suf,
                .display = try allocator.dupe(u8, disp_slice),
                .desc = try allocator.dupe(u8, ""),
            });
        }
        return .{ .start = line.current.start, .items = items };
    }

    if (word.len > 0 and word[0] == '-' and !sh.hasFunction(cmd.value.items) and sh.getBuiltin(cmd.value.items) == null) {
        if (try sh.findInPath(sh.allocator, cmd.value.items)) |path| {
            defer sh.allocator.free(path);
            if (sys.isExecutable(allocator, path)) {
                const opts = try help_cache.getOrLoad(allocator, sh, path, name);
                var items: std.ArrayList(Candidate) = .empty;
                errdefer {
                    for (items.items) |*item| item.deinit(allocator);
                    items.deinit(allocator);
                }
                for (opts) |o| {
                    if (!pattern.startsWithFold(o.opt, word)) continue;
                    const suf = if (std.mem.endsWith(u8, o.opt, "=")) "" else " ";
                    try items.append(allocator, .{
                        .insert = try allocator.dupe(u8, o.opt),
                        .suffix = try allocator.dupe(u8, suf),
                        .display = try allocator.dupe(u8, o.opt),
                        .desc = try allocator.dupe(u8, o.desc),
                    });
                }
                return .{ .start = line.current.start, .items = items };
            }
        }
    }

    return try fileCandidates(allocator, sh, chars, &line, false);
}

fn toCps(allocator: std.mem.Allocator, s: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + step, s.len);
        const cp: u21 = std.unicode.utf8Decode(s[i..end]) catch 0xfffd;
        try out.append(allocator, cp);
        i = end;
    }
    return try out.toOwnedSlice(allocator);
}

test "finds the current word" {
    const a = std.testing.allocator;
    {
        const cps = try toCps(a, "echo a; git ch");
        defer a.free(cps);
        var l = try analyze(a, cps);
        defer l.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), l.words.items.len);
        try std.testing.expectEqualStrings("git", l.words.items[0].value.items);
        try std.testing.expectEqualStrings("ch", l.current.value.items);
        try std.testing.expectEqual(@as(usize, 12), l.current.start);
    }
    {
        const cps = try toCps(a, "cat \"my fi");
        defer a.free(cps);
        var l = try analyze(a, cps);
        defer l.deinit(a);
        try std.testing.expectEqualStrings("my fi", l.current.value.items);
        try std.testing.expectEqual(@as(?u8, '"'), l.quote);
    }
    {
        const cps = try toCps(a, "ls > ou");
        defer a.free(cps);
        var l = try analyze(a, cps);
        defer l.deinit(a);
        try std.testing.expect(l.after_redirect);
    }
    {
        const cps = try toCps(a, "ls a\\ b");
        defer a.free(cps);
        var l = try analyze(a, cps);
        defer l.deinit(a);
        try std.testing.expectEqualStrings("a b", l.current.value.items);
    }
}

test "escaping" {
    const a = std.testing.allocator;
    const e1 = try escape(a, "my file", null);
    defer a.free(e1);
    try std.testing.expectEqualStrings("my\\ file", e1);

    const e2 = try escape(a, "it's", '\'');
    defer a.free(e2);
    try std.testing.expectEqualStrings("it'\\''s", e2);

    const e3 = try escape(a, "$x", '"');
    defer a.free(e3);
    try std.testing.expectEqualStrings("\\$x", e3);

    const e4 = try escape(a, "~/.fleshrc", null);
    defer a.free(e4);
    try std.testing.expectEqualStrings("~/.fleshrc", e4);
}

test "reads help output" {
    const a = std.testing.allocator;
    const help =
        "Usage: ls [OPTION]...\n" ++
        "  -a, --all                  do not ignore entries starting with .\n" ++
        "      --color[=WHEN]         colorize the output\n" ++
        "      --format=WORD          across -x, commas -m\n";
    var opts = try parseHelp(a, help);
    defer {
        for (opts.items) |*o| o.deinit(a);
        opts.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 4), opts.items.len);
    try std.testing.expectEqualStrings("-a", opts.items[0].opt);
    try std.testing.expectEqualStrings("--all", opts.items[1].opt);
    try std.testing.expectEqualStrings("--color", opts.items[2].opt);
    try std.testing.expectEqualStrings("--format=", opts.items[3].opt);
    try std.testing.expectEqualStrings("do not ignore entries starting with .", opts.items[0].desc);
}
