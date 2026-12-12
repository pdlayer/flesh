//! `prompt` builtin: configures segment prompt, transient prompt, and custom segments.

const std = @import("std");
const style = @import("../style.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const prompt_mod = @import("../prompt.zig");
const reg = @import("registry.zig");
const Shell = shell_mod.Shell;

pub const builtin_segments = [_][]const u8{
    "cwd", "user", "host", "char", "status", "duration", "jobs", "time", "git", "venv", "python", "node", "rust",
};

const help_msg = "usage: prompt left|right SEGMENT... | prompt transient on|off|TEXT | prompt segment NAME FUNCTION [--async] [--color STYLE] [--ttl DURATION] [--timeout DURATION] | prompt reset";

fn isBuiltinSegment(name: []const u8) bool {
    for (builtin_segments) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn parseSegment(allocator: std.mem.Allocator, spec: []const u8) !shell_mod.Segment {
    const colon = std.mem.indexOfScalar(u8, spec, ':');
    const name = if (colon) |c| spec[0..c] else spec;
    const opts_str = if (colon) |c| spec[c + 1 ..] else "";
    if (name.len == 0) return error.BadSegment;

    var seg: shell_mod.Segment = .{ .name = try allocator.dupe(u8, name) };
    errdefer seg.deinit(allocator);

    var it = std.mem.splitScalar(u8, opts_str, ',');
    while (it.next()) |o| {
        if (o.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, o, '=');
        const k = if (eq) |e| o[0..e] else o;
        const v = if (eq) |e| o[e + 1 ..] else "on";
        if (std.mem.eql(u8, k, "color")) {
            const sgr = style.parseStyle(allocator, v) catch return error.BadStyle;
            allocator.free(sgr);
        }
        try seg.options.append(allocator, .{
            .key = try allocator.dupe(u8, k),
            .val = try allocator.dupe(u8, v),
        });
    }
    return seg;
}

fn fmtDur(allocator: std.mem.Allocator, ms: u64) ![]u8 {
    if (ms % 1000 == 0) return std.fmt.allocPrint(allocator, "{d}s", .{ms / 1000});
    return std.fmt.allocPrint(allocator, "{d}ms", .{ms});
}

fn formatSegment(allocator: std.mem.Allocator, s: *const shell_mod.Segment) ![]u8 {
    if (s.options.items.len == 0) return try allocator.dupe(u8, s.name);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, s.name);
    try out.append(allocator, ':');
    for (s.options.items, 0..) |o, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, o.key);
        if (!std.mem.eql(u8, o.val, "on")) {
            try out.append(allocator, '=');
            try out.appendSlice(allocator, o.val);
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn prompt(sh: *Shell, args: []const []const u8) i32 {
    if (args.len < 2) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        var cnames: std.ArrayList([]const u8) = .empty;
        defer cnames.deinit(sh.allocator);
        var cit = sh.prompt.custom.keyIterator();
        while (cit.next()) |k| cnames.append(sh.allocator, k.*) catch {};
        std.mem.sort([]const u8, cnames.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (cnames.items) |cname| {
            const c = sh.prompt.custom.getPtr(cname).?;
            const line = std.fmt.allocPrint(sh.allocator, "prompt segment {s} {s}", .{ cname, c.function }) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
            if (c.is_async) out.appendSlice(sh.allocator, " --async") catch {};
            if (c.ttl_ms > 0) {
                const t = fmtDur(sh.allocator, c.ttl_ms) catch continue;
                defer sh.allocator.free(t);
                const col = std.fmt.allocPrint(sh.allocator, " --ttl {s}", .{t}) catch continue;
                defer sh.allocator.free(col);
                out.appendSlice(sh.allocator, col) catch {};
            }
            if (c.timeout_ms != 3000) {
                const t = fmtDur(sh.allocator, c.timeout_ms) catch continue;
                defer sh.allocator.free(t);
                const col = std.fmt.allocPrint(sh.allocator, " --timeout {s}", .{t}) catch continue;
                defer sh.allocator.free(col);
                out.appendSlice(sh.allocator, col) catch {};
            }
            if (c.style.len > 0) {
                const q = vars_cmd.shellQuote(sh.allocator, c.style) catch continue;
                defer sh.allocator.free(q);
                const col = std.fmt.allocPrint(sh.allocator, " --color {s}", .{q}) catch continue;
                defer sh.allocator.free(col);
                out.appendSlice(sh.allocator, col) catch {};
            }
            out.append(sh.allocator, '\n') catch {};
        }
        appendSide(sh.allocator, &out, "prompt left", sh.prompt.left.items);
        appendSide(sh.allocator, &out, "prompt right", sh.prompt.right.items);
        if (sh.prompt.transient) |t| {
            const q = vars_cmd.shellQuote(sh.allocator, t) catch return 1;
            defer sh.allocator.free(q);
            const line = std.fmt.allocPrint(sh.allocator, "prompt transient {s}\n", .{q}) catch return 1;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
        } else {
            out.appendSlice(sh.allocator, "prompt transient off\n") catch {};
        }
        _ = sh.writeOut(out.items);
        return 0;
    }

    const sub = args[1];
    if (std.mem.eql(u8, sub, "left") or std.mem.eql(u8, sub, "right")) {
        var segs: std.ArrayList(shell_mod.Segment) = .empty;
        errdefer {
            for (segs.items) |*s| s.deinit(sh.allocator);
            segs.deinit(sh.allocator);
        }
        for (args[2..]) |spec| {
            const s = parseSegment(sh.allocator, spec) catch {
                sh.errPrint("prompt: {s}: invalid segment", .{spec});
                for (segs.items) |*x| x.deinit(sh.allocator);
                segs.deinit(sh.allocator);
                return 2;
            };
            if (!isBuiltinSegment(s.name) and !sh.prompt.custom.contains(s.name)) {
                sh.errPrint("prompt: {s}: unknown segment (define it first with `prompt segment`)", .{s.name});
                var mut_s = s;
                mut_s.deinit(sh.allocator);
                for (segs.items) |*x| x.deinit(sh.allocator);
                segs.deinit(sh.allocator);
                return 2;
            }
            segs.append(sh.allocator, s) catch return 1;
        }
        const target = if (std.mem.eql(u8, sub, "left")) &sh.prompt.left else &sh.prompt.right;
        for (target.items) |*s| s.deinit(sh.allocator);
        target.deinit(sh.allocator);
        target.* = segs;
        return 0;
    }

    if (std.mem.eql(u8, sub, "transient")) {
        if (sh.prompt.transient) |t| sh.allocator.free(t);
        if (args.len < 3 or std.mem.eql(u8, args[2], "on")) {
            sh.prompt.transient = sh.allocator.dupe(u8, "\\$ ") catch null;
        } else if (std.mem.eql(u8, args[2], "off")) {
            sh.prompt.transient = null;
        } else {
            sh.prompt.transient = sh.allocator.dupe(u8, args[2]) catch null;
        }
        return 0;
    }

    if (std.mem.eql(u8, sub, "segment")) {
        if (args.len < 4) return reg.usage(sh, "prompt", help_msg);
        const name = args[2];
        const func = args[3];
        if (isBuiltinSegment(name)) {
            sh.errPrint("prompt: {s}: is a built-in segment", .{name});
            return 2;
        }
        var is_async = false;
        var st_str: []const u8 = "";
        var ttl_ms: u64 = 0;
        var timeout_ms: u64 = 3000;
        var i: usize = 4;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--async")) {
                is_async = true;
            } else if (std.mem.eql(u8, args[i], "--color")) {
                i += 1;
                if (i >= args.len) return reg.usage(sh, "prompt", "--color: style expected");
                const sgr = style.parseStyle(sh.allocator, args[i]) catch {
                    sh.errPrint("prompt: {s}: invalid style", .{args[i]});
                    return 2;
                };
                sh.allocator.free(sgr);
                st_str = args[i];
            } else if (std.mem.eql(u8, args[i], "--ttl")) {
                i += 1;
                if (i >= args.len) return reg.usage(sh, "prompt", "--ttl: duration expected");
                ttl_ms = prompt_mod.parseSecs(args[i]) orelse {
                    sh.errPrint("prompt: {s}: invalid duration", .{args[i]});
                    return 2;
                };
            } else if (std.mem.eql(u8, args[i], "--timeout")) {
                i += 1;
                if (i >= args.len) return reg.usage(sh, "prompt", "--timeout: duration expected");
                timeout_ms = prompt_mod.parseSecs(args[i]) orelse {
                    sh.errPrint("prompt: {s}: invalid duration", .{args[i]});
                    return 2;
                };
            } else {
                sh.errPrint("prompt: {s}: unknown option", .{args[i]});
                return 2;
            }
        }
        const seg: shell_mod.CustomSegment = .{
            .function = sh.allocator.dupe(u8, func) catch return 1,
            .is_async = is_async,
            .style = sh.allocator.dupe(u8, st_str) catch return 1,
            .ttl_ms = ttl_ms,
            .timeout_ms = timeout_ms,
        };
        const gop = sh.prompt.custom.getOrPut(sh.allocator, name) catch return 1;
        if (gop.found_existing) {
            gop.value_ptr.deinit(sh.allocator);
        } else {
            gop.key_ptr.* = sh.allocator.dupe(u8, name) catch return 1;
        }
        gop.value_ptr.* = seg;
        return 0;
    }

    if (std.mem.eql(u8, sub, "reset")) {
        sh.prompt.deinit(sh.allocator);
        sh.prompt = .{};
        return 0;
    }

    return reg.usage(sh, "prompt", help_msg);
}

fn appendSide(allocator: std.mem.Allocator, out: *std.ArrayList(u8), prefix: []const u8, segs: []const shell_mod.Segment) void {
    out.appendSlice(allocator, prefix) catch return;
    out.append(allocator, ' ') catch return;
    for (segs, 0..) |*s, i| {
        if (i > 0) out.append(allocator, ' ') catch return;
        const formatted = formatSegment(allocator, s) catch continue;
        defer allocator.free(formatted);
        out.appendSlice(allocator, formatted) catch {};
    }
    out.append(allocator, '\n') catch {};
}
