//! Prompt strings: backslash escapes (`\u@\h \w \$`) + POSIX parameter expansion,
//! and segmented prompts configured via the `prompt` builtin.

const std = @import("std");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const style_mod = @import("style.zig");
const expand = @import("expand.zig");

const Shell = shell_mod.Shell;
const Segment = shell_mod.Segment;

const Passwd = extern struct {
    pw_name: ?[*:0]const u8,
};

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    _pad: [16]c_long,
};

extern "c" fn getpwuid(uid: u32) ?*const Passwd;
extern "c" fn gethostname(name: [*]u8, len: usize) c_int;
extern "c" fn time(tloc: ?*isize) isize;
extern "c" fn localtime_r(timep: *const isize, result: *Tm) ?*Tm;

pub const Ctx = struct {
    duration_ms: u64 = 0,
};

/// Source run in the background to tell whether the work tree has uncommitted changes.
pub const git_dirty_cmd: []const u8 = "git diff --quiet --ignore-submodules HEAD -- 2>/dev/null || echo '*'";

pub const git_status_cmd: []const u8 = "git status --porcelain=v1 --branch --ignore-submodules=dirty 2>/dev/null | awk '/^## /{if(index($0,\"ahead \")>0){t=substr($0,index($0,\"ahead \")+6);a=t+0} if(index($0,\"behind \")>0){t=substr($0,index($0,\"behind \")+7);b=t+0} next} /^[?][?]/{u++;next} {x=substr($0,1,1);y=substr($0,2,1); if((x==\"D\"&&y==\"D\")||(x==\"A\"&&y==\"U\")||(x==\"U\"&&y==\"A\")||(x==\"D\"&&y==\"U\")||(x==\"U\"&&y==\"D\")||(x==\"A\"&&y==\"A\")||(x==\"U\"&&y==\"U\"))c++; else{if(x!=\" \"&&x!=\"?\")s++; if(y==\"M\"||y==\"D\"||y==\"R\"||y==\"C\"||y==\"T\")m++}} END{printf \"staged=%d modified=%d untracked=%d conflicted=%d ahead=%d behind=%d\",s,m,u,c,a,b}'";

pub const python_version_cmd: []const u8 = "python3 --version 2>/dev/null | awk '{print $2}'";
pub const node_version_cmd: []const u8 = "node --version 2>/dev/null | sed 's/^v//'";
pub const rust_version_cmd: []const u8 = "rustc --version 2>/dev/null | awk '{print $2}'";

fn formatGitStatus(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var staged: u64 = 0;
    var modified: u64 = 0;
    var untracked: u64 = 0;
    var conflicted: u64 = 0;
    var ahead: u64 = 0;
    var behind: u64 = 0;
    var it = std.mem.splitScalar(u8, raw, ' ');
    while (it.next()) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        const v = std.fmt.parseInt(u64, tok[eq + 1 ..], 10) catch continue;
        const k = tok[0..eq];
        if (std.mem.eql(u8, k, "staged")) staged = v else if (std.mem.eql(u8, k, "modified")) modified = v else if (std.mem.eql(u8, k, "untracked")) untracked = v else if (std.mem.eql(u8, k, "conflicted")) conflicted = v else if (std.mem.eql(u8, k, "ahead")) ahead = v else if (std.mem.eql(u8, k, "behind")) behind = v;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const rows = [_]struct { sym: []const u8, n: u64 }{
        .{ .sym = "!", .n = conflicted },
        .{ .sym = "+", .n = staged },
        .{ .sym = "~", .n = modified },
        .{ .sym = "?", .n = untracked },
        .{ .sym = "↑", .n = ahead },
        .{ .sym = "↓", .n = behind },
    };
    for (rows) |r| {
        if (r.n == 0) continue;
        try out.append(allocator, ' ');
        const part = try std.fmt.allocPrint(allocator, "{s}{d}", .{ r.sym, r.n });
        defer allocator.free(part);
        try out.appendSlice(allocator, part);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn markerPresent(sh: *const Shell, name: []const u8) bool {
    if (std.mem.eql(u8, name, "python")) {
        if (sh.getVarSlice("VIRTUAL_ENV")) |v| {
            if (v.len > 0) return true;
        }
        return hasMarkerFile(sh, "pyproject.toml") or hasMarkerFile(sh, "setup.py") or hasMarkerFile(sh, "Pipfile");
    }
    if (std.mem.eql(u8, name, "node")) return hasMarkerFile(sh, "package.json");
    if (std.mem.eql(u8, name, "rust")) return hasMarkerFile(sh, "Cargo.toml");
    return false;
}

fn hasMarkerFile(sh: *const Shell, marker: []const u8) bool {
    const a = sh.allocator;
    const pwd = sh.getVarSlice("PWD") orelse ".";
    const p = std.fmt.allocPrint(a, "{s}/{s}", .{ pwd, marker }) catch return false;
    defer a.free(p);
    return sys.isFile(a, p);
}

fn cfgVersion(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        for ([_][]const u8{ "version_info", "version" }) |k| {
            if (!std.mem.startsWith(u8, t, k)) continue;
            var rest = std.mem.trimStart(u8, t[k.len..], " \t");
            if (!std.mem.startsWith(u8, rest, "=")) continue;
            rest = std.mem.trim(u8, rest[1..], " \t\r");
            if (rest.len > 0) return rest;
        }
    }
    return null;
}

pub fn venvPythonVersion(sh: *const Shell) ?[]u8 {
    const a = sh.allocator;
    const v = sh.getVarSlice("VIRTUAL_ENV") orelse return null;
    if (v.len == 0) return null;
    const p = std.fmt.allocPrint(a, "{s}/pyvenv.cfg", .{v}) catch return null;
    defer a.free(p);
    const text = readSmallFile(a, p) orelse return null;
    defer a.free(text);
    const ver = cfgVersion(text) orelse return null;
    return a.dupe(u8, ver) catch null;
}

pub fn render(sh: *Shell, var_name: []const u8) ![]u8 {
    const raw = sh.getVarSlice(var_name) orelse "";
    return renderText(sh, raw);
}

pub fn renderText(sh: *Shell, raw: []const u8) ![]u8 {
    const decoded = if (sh.opts.posix)
        try sh.allocator.dupe(u8, raw)
    else
        try decode(sh, raw);
    defer sh.allocator.free(decoded);
    return expand.expandPrompt(sh, decoded);
}

fn decode(sh: *const Shell, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(sh.allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            try out.append(sh.allocator, raw[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) {
            try out.append(sh.allocator, '\\');
            break;
        }
        const ch = raw[i];
        i += 1;
        switch (ch) {
            'u' => {
                const u = try getUser(sh.allocator);
                defer sh.allocator.free(u);
                try out.appendSlice(sh.allocator, u);
            },
            'h' => {
                const h = getHostname(sh.allocator);
                defer sh.allocator.free(h);
                const short = if (std.mem.indexOfScalar(u8, h, '.')) |dot| h[0..dot] else h;
                try out.appendSlice(sh.allocator, short);
            },
            'H' => {
                const h = getHostname(sh.allocator);
                defer sh.allocator.free(h);
                try out.appendSlice(sh.allocator, h);
            },
            'w' => {
                const p = try tildePwd(sh);
                defer sh.allocator.free(p);
                try out.appendSlice(sh.allocator, p);
            },
            'W' => {
                const p = try tildePwd(sh);
                defer sh.allocator.free(p);
                const base = if (std.mem.eql(u8, p, "/") or std.mem.eql(u8, p, "~"))
                    p
                else if (std.mem.lastIndexOfScalar(u8, p, '/')) |s|
                    p[s + 1 ..]
                else
                    p;
                try out.appendSlice(sh.allocator, base);
            },
            '$' => try out.append(sh.allocator, if (sys.geteuid() == 0) '#' else '$'),
            'n' => try out.append(sh.allocator, '\n'),
            't' => {
                var buf: [16]u8 = undefined;
                try out.appendSlice(sh.allocator, formatClock(&buf, true));
            },
            'A' => {
                var buf: [16]u8 = undefined;
                try out.appendSlice(sh.allocator, formatClock(&buf, false));
            },
            'j' => {
                var buf: [24]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{sh.jobs.items.len}) catch "";
                try out.appendSlice(sh.allocator, s);
            },
            'e' => try out.append(sh.allocator, 0x1b),
            'a' => try out.append(sh.allocator, 0x07),
            '[', ']' => {},
            '\\' => try out.append(sh.allocator, '\\'),
            else => {
                try out.append(sh.allocator, '\\');
                try out.append(sh.allocator, ch);
            },
        }
    }
    return try out.toOwnedSlice(sh.allocator);
}

fn getUser(allocator: std.mem.Allocator) ![]u8 {
    if (sys.getenv("USER")) |u| return allocator.dupe(u8, u);
    const pw = getpwuid(sys.geteuid()) orelse return allocator.dupe(u8, "");
    const name = pw.pw_name orelse return allocator.dupe(u8, "");
    return allocator.dupe(u8, std.mem.span(name));
}

fn getHostname(allocator: std.mem.Allocator) []u8 {
    var buf: [256]u8 = undefined;
    if (gethostname(&buf, buf.len) != 0) return allocator.dupe(u8, "") catch &.{};
    const end = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
    return allocator.dupe(u8, buf[0..end]) catch &.{};
}

fn tildePwd(sh: *const Shell) ![]u8 {
    const pwd = sh.getVarSlice("PWD") orelse "";
    if (sh.getVarSlice("HOME")) |h| {
        if (h.len > 0 and !std.mem.eql(u8, h, "/")) {
            if (std.mem.eql(u8, pwd, h)) return sh.allocator.dupe(u8, "~");
            if (std.mem.startsWith(u8, pwd, h) and pwd.len > h.len and pwd[h.len] == '/') {
                return std.fmt.allocPrint(sh.allocator, "~{s}", .{pwd[h.len..]});
            }
        }
    }
    return sh.allocator.dupe(u8, pwd);
}

fn formatClock(buf: *[16]u8, seconds: bool) []const u8 {
    var now: isize = time(null);
    var tm: Tm = std.mem.zeroes(Tm);
    _ = localtime_r(&now, &tm);
    if (seconds) {
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
            @as(u32, @intCast(@max(tm.tm_hour, 0))),
            @as(u32, @intCast(@max(tm.tm_min, 0))),
            @as(u32, @intCast(@max(tm.tm_sec, 0))),
        }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(tm.tm_hour, 0))),
        @as(u32, @intCast(@max(tm.tm_min, 0))),
    }) catch "";
}

fn defaultStyle(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "cwd")) return "blue,bold";
    if (std.mem.eql(u8, name, "user") or std.mem.eql(u8, name, "host")) return "green";
    if (std.mem.eql(u8, name, "status")) return "red";
    if (std.mem.eql(u8, name, "duration")) return "yellow";
    if (std.mem.eql(u8, name, "jobs")) return "cyan";
    if (std.mem.eql(u8, name, "time")) return "brightblack";
    if (std.mem.eql(u8, name, "git")) return "magenta";
    if (std.mem.eql(u8, name, "venv")) return "cyan";
    if (std.mem.eql(u8, name, "python")) return "yellow";
    if (std.mem.eql(u8, name, "node")) return "green";
    if (std.mem.eql(u8, name, "rust")) return "red";
    return "none";
}

fn clean(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, s.len);
    for (s, 0..) |b, i| {
        out[i] = if (b < 0x20 or b == 0x7f) '?' else b;
    }
    return out;
}

fn cleanCustom(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b == 0x1b) {
            if (i + 1 < s.len and s[i + 1] == '[') {
                var j = i + 2;
                while (j < s.len and s[j] >= 0x30 and s[j] <= 0x3f) : (j += 1) {}
                while (j < s.len and s[j] >= 0x20 and s[j] <= 0x2f) : (j += 1) {}
                if (j < s.len and s[j] >= 0x40 and s[j] <= 0x7e) {
                    try out.appendSlice(allocator, s[i .. j + 1]);
                    i = j + 1;
                    continue;
                }
                i = @max(j, i + 1);
                continue;
            }
            i += 1;
            continue;
        }
        if (b == '\t' or b == '\n') {
            try out.append(allocator, ' ');
        } else if (b >= 0x20 and b != 0x7f) {
            try out.append(allocator, b);
        }
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

pub fn segmentKey(allocator: std.mem.Allocator, seg: *const Segment) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, seg.name);
    for (seg.options.items) |o| {
        if (std.mem.eql(u8, o.key, "color")) continue;
        try out.append(allocator, 0x01);
        try out.appendSlice(allocator, o.key);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, o.val);
    }
    return try out.toOwnedSlice(allocator);
}

fn durationText(allocator: std.mem.Allocator, ms: u64) ![]u8 {
    const s = ms / 1000;
    if (s >= 3600) {
        return std.fmt.allocPrint(allocator, "{d}h{d:0>2}m", .{ s / 3600, (s % 3600) / 60 });
    } else if (s >= 60) {
        return std.fmt.allocPrint(allocator, "{d}m{d:0>2}s", .{ s / 60, s % 60 });
    } else {
        return std.fmt.allocPrint(allocator, "{d}.{d}s", .{ s, (ms % 1000) / 100 });
    }
}

pub fn parseSecs(v_in: []const u8) ?u64 {
    const v = std.mem.trim(u8, v_in, " \t");
    var num_s = v;
    var mult: f64 = 1000.0;
    if (std.mem.endsWith(u8, v, "ms")) {
        num_s = v[0 .. v.len - 2];
        mult = 1.0;
    } else if (std.mem.endsWith(u8, v, "m")) {
        num_s = v[0 .. v.len - 1];
        mult = 60_000.0;
    } else if (std.mem.endsWith(u8, v, "s")) {
        num_s = v[0 .. v.len - 1];
        mult = 1000.0;
    }
    const f = std.fmt.parseFloat(f64, num_s) catch return null;
    if (f < 0) return 0;
    return @intFromFloat(f * mult);
}

/// Reads the current git branch straight from `.git/HEAD` without spawning git.
pub fn gitBranch(allocator: std.mem.Allocator, pwd: []const u8) ?[]u8 {
    var dir = allocator.dupe(u8, pwd) catch return null;
    defer allocator.free(dir);
    while (true) {
        const dot = if (std.mem.eql(u8, dir, "/"))
            allocator.dupe(u8, "/.git") catch return null
        else
            std.fmt.allocPrint(allocator, "{s}/.git", .{dir}) catch return null;
        defer allocator.free(dot);

        var gitdir: ?[]u8 = null;
        defer if (gitdir) |g| allocator.free(g);

        if (sys.isDir(allocator, dot)) {
            gitdir = allocator.dupe(u8, dot) catch null;
        } else if (sys.isFile(allocator, dot)) {
            if (readSmallFile(allocator, dot)) |txt| {
                defer allocator.free(txt);
                if (std.mem.startsWith(u8, txt, "gitdir:")) {
                    const rel = std.mem.trim(u8, txt[7..], " \t\r\n");
                    if (rel.len > 0 and rel[0] == '/') {
                        gitdir = allocator.dupe(u8, rel) catch null;
                    } else {
                        gitdir = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, rel }) catch null;
                    }
                }
            }
        }

        if (gitdir) |g| {
            const head_path = std.fmt.allocPrint(allocator, "{s}/HEAD", .{g}) catch return null;
            defer allocator.free(head_path);
            const head_raw = readSmallFile(allocator, head_path) orelse return null;
            defer allocator.free(head_raw);
            const head = std.mem.trim(u8, head_raw, " \t\r\n");
            if (std.mem.startsWith(u8, head, "ref: refs/heads/")) {
                return allocator.dupe(u8, head[16..]) catch null;
            }
            const short_len = @min(head.len, 7);
            return allocator.dupe(u8, head[0..short_len]) catch null;
        }

        if (dir.len == 0 or std.mem.eql(u8, dir, "/")) return null;
        const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return null;
        const parent = if (slash == 0) "/" else dir[0..slash];
        const next = allocator.dupe(u8, parent) catch return null;
        allocator.free(dir);
        dir = next;
    }
}

fn readSmallFile(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const fd = sys.openPath(allocator, path, .{ .ACCMODE = .RDONLY }) catch return null;
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [512]u8 = undefined;
    while (out.items.len < 4096) {
        const n = sys.readSome(fd, &buf) catch break;
        if (n == 0) break;
        out.appendSlice(allocator, buf[0..n]) catch break;
    }
    return out.toOwnedSlice(allocator) catch null;
}

fn segmentText(
    sh: *const Shell,
    seg: *const Segment,
    cache: *const std.StringHashMapUnmanaged([]u8),
    ctx: Ctx,
) ![]u8 {
    const a = sh.allocator;
    if (std.mem.eql(u8, seg.name, "cwd")) {
        const p = try tildePwd(sh);
        if (seg.option("depth")) |d_str| {
            if (std.fmt.parseInt(usize, d_str, 10) catch null) |n| {
                if (n > 0) {
                    var slashes: usize = 0;
                    for (p) |ch| if (ch == '/') {
                        slashes += 1;
                    };
                    if (slashes > n) {
                        defer a.free(p);
                        // Keep last `n` slash-separated components.
                        var idx = p.len;
                        var rem = n;
                        while (idx > 0) {
                            idx -= 1;
                            if (p[idx] == '/') {
                                rem -= 1;
                                if (rem == 0) break;
                            }
                        }
                        return std.fmt.allocPrint(a, "...{s}", .{p[idx..]});
                    }
                }
            }
        }
        return p;
    }
    if (std.mem.eql(u8, seg.name, "user")) return getUser(a);
    if (std.mem.eql(u8, seg.name, "host")) {
        const h = getHostname(a);
        defer a.free(h);
        const short = if (std.mem.indexOfScalar(u8, h, '.')) |dot| h[0..dot] else h;
        return a.dupe(u8, short);
    }
    if (std.mem.eql(u8, seg.name, "char")) return a.dupe(u8, if (sys.geteuid() == 0) "#" else "$");
    if (std.mem.eql(u8, seg.name, "status")) {
        if (sh.status == 0) return a.dupe(u8, "");
        if (sh.status > 128) {
            if (try sys.signalName(a, sh.status - 128)) |sn| return sn;
        }
        return std.fmt.allocPrint(a, "{d}", .{sh.status});
    }
    if (std.mem.eql(u8, seg.name, "duration")) {
        const min = if (seg.option("min")) |m| (parseSecs(m) orelse 2000) else 2000;
        if (ctx.duration_ms >= min and ctx.duration_ms > 0) {
            return durationText(a, ctx.duration_ms);
        }
        return a.dupe(u8, "");
    }
    if (std.mem.eql(u8, seg.name, "jobs")) {
        const n = sh.jobs.items.len;
        return switch (n) {
            0 => a.dupe(u8, ""),
            1 => a.dupe(u8, "1 job"),
            else => std.fmt.allocPrint(a, "{d} jobs", .{n}),
        };
    }
    if (std.mem.eql(u8, seg.name, "time")) {
        var buf: [16]u8 = undefined;
        return a.dupe(u8, formatClock(&buf, seg.option("seconds") != null));
    }
    if (std.mem.eql(u8, seg.name, "git")) {
        const pwd = sh.getVarSlice("PWD") orelse "";
        if (gitBranch(a, pwd)) |branch| {
            defer a.free(branch);
            const dirty = if (seg.option("dirty") != null) (cache.get("git:dirty") orelse "") else "";
            const suffix = if (seg.option("status") != null)
                (formatGitStatus(a, cache.get("git:status") orelse "") catch try a.dupe(u8, ""))
            else
                try a.dupe(u8, "");
            defer a.free(suffix);
            return std.fmt.allocPrint(a, "{s}{s}{s}", .{ branch, dirty, suffix });
        }
        return a.dupe(u8, "");
    }
    if (std.mem.eql(u8, seg.name, "venv")) {
        if (sh.getVarSlice("VIRTUAL_ENV")) |v| {
            const base = if (std.mem.lastIndexOfScalar(u8, v, '/')) |s| v[s + 1 ..] else v;
            return a.dupe(u8, base);
        }
        if (sh.getVarSlice("CONDA_DEFAULT_ENV")) |ce| return a.dupe(u8, ce);
        return a.dupe(u8, "");
    }
    if (std.mem.eql(u8, seg.name, "python")) {
        if (!markerPresent(sh, "python")) return a.dupe(u8, "");
        if (venvPythonVersion(sh)) |v| {
            defer a.free(v);
            return std.fmt.allocPrint(a, "python {s}", .{v});
        }
        const v = cache.get("python") orelse "";
        if (v.len == 0) return a.dupe(u8, "");
        return std.fmt.allocPrint(a, "python {s}", .{v});
    }
    if (std.mem.eql(u8, seg.name, "node") or std.mem.eql(u8, seg.name, "rust")) {
        if (!markerPresent(sh, seg.name)) return a.dupe(u8, "");
        const v = cache.get(seg.name) orelse "";
        if (v.len == 0) return a.dupe(u8, "");
        return std.fmt.allocPrint(a, "{s} {s}", .{ seg.name, v });
    }
    const key = try segmentKey(a, seg);
    defer a.free(key);
    return a.dupe(u8, cache.get(key) orelse "");
}

/// Renders one side of a segment prompt. Empty segments disappear along with their separator.
pub fn renderSegments(
    sh: *const Shell,
    segs: []const Segment,
    cache: *const std.StringHashMapUnmanaged([]u8),
    ctx: Ctx,
    trailing_space: bool,
) ![]u8 {
    const a = sh.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;

    for (segs) |*seg| {
        const raw = try segmentText(sh, seg, cache, ctx);
        defer a.free(raw);
        const is_custom = sh.prompt.custom.contains(seg.name);
        const text = if (is_custom) try cleanCustom(a, raw) else try clean(a, raw);
        defer a.free(text);
        if (text.len == 0) continue;
        const has_esc = std.mem.indexOfScalar(u8, text, 0x1b) != null;

        var style_spec: []const u8 = defaultStyle(seg.name);
        if (seg.option("color")) |col| {
            style_spec = col;
        } else if (sh.prompt.custom.get(seg.name)) |cust| {
            if (cust.style.len > 0) style_spec = cust.style;
        }
        if (std.mem.eql(u8, seg.name, "char") and seg.option("color") == null and sh.status != 0) {
            style_spec = "red";
        }

        const sgr = style_mod.parseStyle(a, style_spec) catch try a.dupe(u8, "");
        defer a.free(sgr);

        if (count > 0) try out.append(a, ' ');
        if (sgr.len == 0) {
            try out.appendSlice(a, text);
            if (has_esc and !std.mem.endsWith(u8, text, "\x1b[0m")) {
                try out.appendSlice(a, "\x1b[0m");
            }
        } else {
            try out.appendSlice(a, sgr);
            try out.appendSlice(a, text);
            try out.appendSlice(a, "\x1b[0m");
        }
        count += 1;
    }

    if (trailing_space and out.items.len > 0) {
        try out.append(a, ' ');
    }
    return try out.toOwnedSlice(a);
}

test "cleanCustom keeps CSI, drops other controls" {
    const a = std.testing.allocator;
    const c1 = try cleanCustom(a, "\x1b[32mOK\x1b[0m");
    defer a.free(c1);
    try std.testing.expectEqualStrings("\x1b[32mOK\x1b[0m", c1);

    const c2 = try cleanCustom(a, "a\x07b\x1bc\td\ne");
    defer a.free(c2);
    try std.testing.expectEqualStrings("abc d e", c2);

    const c3 = try cleanCustom(a, "x\x1b[32");
    defer a.free(c3);
    try std.testing.expectEqualStrings("x", c3);
}

test "formatGitStatus" {
    const a = std.testing.allocator;
    const s1 = try formatGitStatus(a, "staged=1 modified=2 untracked=3 conflicted=0 ahead=0 behind=0");
    defer a.free(s1);
    try std.testing.expectEqualStrings(" +1 ~2 ?3", s1);

    const s2 = try formatGitStatus(a, "staged=0 modified=0 untracked=0 conflicted=1 ahead=2 behind=1");
    defer a.free(s2);
    try std.testing.expectEqualStrings(" !1 ↑2 ↓1", s2);

    const s3 = try formatGitStatus(a, "");
    defer a.free(s3);
    try std.testing.expectEqualStrings("", s3);
}

test "cfgVersion" {
    try std.testing.expectEqualStrings("3.12.4", cfgVersion("home = /usr\nversion_info = 3.12.4\n") orelse "");
    try std.testing.expectEqualStrings("3.11.0", cfgVersion("version = 3.11.0\r\n") orelse "");
    try std.testing.expect(cfgVersion("home = /usr\n") == null);
}

test "segmentKey includes options except color" {
    const a = std.testing.allocator;
    var seg: Segment = .{ .name = try a.dupe(u8, "k8s") };
    defer seg.deinit(a);
    try seg.options.append(a, .{ .key = try a.dupe(u8, "foo"), .val = try a.dupe(u8, "bar") });
    try seg.options.append(a, .{ .key = try a.dupe(u8, "color"), .val = try a.dupe(u8, "red") });
    const key = try segmentKey(a, &seg);
    defer a.free(key);
    try std.testing.expectEqualStrings("k8s\x01foo=bar", key);
}
