//! File descriptor redirections: < > >> >| <> <& >& &> &>> << <<- <<<.

const std = @import("std");
const posix = std.posix;
const ast = @import("ast.zig");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const expand = @import("expand.zig");
const Shell = shell_mod.Shell;

pub const SavedEntry = struct {
    fd: i32,
    copy: ?i32,
};

pub const SavedFds = struct {
    entries: std.ArrayList(SavedEntry) = .empty,

    pub fn forget(self: *SavedFds, allocator: std.mem.Allocator) void {
        for (self.entries.items) |e| {
            if (e.copy) |c| sys.close(c);
        }
        self.entries.deinit(allocator);
    }

    pub fn restore(self: *SavedFds, allocator: std.mem.Allocator) void {
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.entries.items[i];
            if (e.copy) |c| {
                sys.dup2(c, e.fd) catch {};
                sys.close(c);
            } else {
                sys.close(e.fd);
            }
        }
        self.entries.deinit(allocator);
    }
};

const pipe_safe: usize = 60 * 1024;

pub const RedirError = error{
    RedirectFailed,
    OutOfMemory,
};

pub fn applyRedirects(sh: *Shell, rs: []const ast.Redirect, err_out: *?[]u8) RedirError!SavedFds {
    err_out.* = null;
    var saved: SavedFds = .{};
    for (rs) |r| {
        applyOne(sh, r, &saved, err_out) catch |e| {
            saved.restore(sh.allocator);
            return e;
        };
    }
    return saved;
}

fn saveFd(allocator: std.mem.Allocator, saved: *SavedFds, fd: i32) !void {
    for (saved.entries.items) |e| {
        if (e.fd == fd) return;
    }
    const copy: ?i32 = if (sys.fdIsOpen(fd)) sys.saveFd(fd) else null;
    try saved.entries.append(allocator, .{ .fd = fd, .copy = copy });
}

fn applyOne(sh: *Shell, r: ast.Redirect, saved: *SavedFds, err_out: *?[]u8) RedirError!void {
    if (r.op == .output_both or r.op == .append_both) {
        const op: ast.RedirOp = if (r.op == .output_both) .output else .append;
        try applyOne(sh, .{ .fd = 1, .op = op, .target = r.target }, saved, err_out);
        var parts = [_]ast.WordPart{.{ .literal = "1" }};
        return applyOne(sh, .{ .fd = 2, .op = .dup_output, .target = .{ .parts = &parts } }, saved, err_out);
    }

    const fd: i32 = r.fd orelse switch (r.op) {
        .input, .read_write, .dup_input, .here_doc, .here_string => 0,
        else => 1,
    };

    const text = expand.expandString(sh, sh.allocator, r.target, err_out) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return error.RedirectFailed;
    };
    defer sh.allocator.free(text);

    const src: i32 = switch (r.op) {
        .here_doc => try heredocFd(sh, text, err_out),
        .here_string => blk: {
            const with_nl = try std.fmt.allocPrint(sh.allocator, "{s}\n", .{text});
            defer sh.allocator.free(with_nl);
            break :blk try heredocFd(sh, with_nl, err_out);
        },
        .dup_input, .dup_output => {
            if (r.fd_var) |name| {
                if (std.mem.eql(u8, text, "-")) {
                    if (sh.getVarSlice(name)) |v| {
                        const n = std.fmt.parseInt(i32, v, 10) catch -1;
                        if (n >= 0) sys.close(n);
                    }
                    return;
                }
                const n = std.fmt.parseInt(i32, text, 10) catch {
                    err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: bad file descriptor", .{text});
                    return error.RedirectFailed;
                };
                if (!sys.fdIsOpen(n)) {
                    err_out.* = try std.fmt.allocPrint(sh.allocator, "{d}: bad file descriptor", .{n});
                    return error.RedirectFailed;
                }
                const newfd = sys.dupToAtLeast(n, 10) orelse {
                    err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
                    return error.RedirectFailed;
                };
                var nbuf: [16]u8 = undefined;
                const ns = std.fmt.bufPrint(&nbuf, "{d}", .{newfd}) catch "10";
                sh.setVar(name, ns) catch {
                    sys.close(newfd);
                    err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: cannot allocate descriptor", .{name});
                    return error.RedirectFailed;
                };
                try saved.entries.append(sh.allocator, .{ .fd = newfd, .copy = null });
                return;
            }
            if (std.mem.eql(u8, text, "-")) {
                try saveFd(sh.allocator, saved, fd);
                sys.close(fd);
                return;
            }
            const n = std.fmt.parseInt(i32, text, 10) catch {
                err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: bad file descriptor", .{text});
                return error.RedirectFailed;
            };
            if (n == fd) return;
            if (!sys.fdIsOpen(n)) {
                err_out.* = try std.fmt.allocPrint(sh.allocator, "{d}: bad file descriptor", .{n});
                return error.RedirectFailed;
            }
            try saveFd(sh.allocator, saved, fd);
            sys.dup2(n, fd) catch {
                err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
                return error.RedirectFailed;
            };
            return;
        },
        else => blk: {
            var flags: posix.O = switch (r.op) {
                .input => .{ .ACCMODE = .RDONLY },
                .read_write => .{ .ACCMODE = .RDWR, .CREAT = true },
                .append => .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
                .output => out_blk: {
                    if (sh.opts.noclobber and sys.isFile(sh.allocator, text)) {
                        err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: cannot overwrite existing file", .{text});
                        return error.RedirectFailed;
                    }
                    break :out_blk .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
                },
                else => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
            };
            flags.CLOEXEC = true;
            break :blk sys.openPath(sh.allocator, text, flags) catch {
                err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: {s}", .{ text, sys.strerrorSlice(sys.errnoCode()) });
                return error.RedirectFailed;
            };
        },
    };

    if (r.fd_var) |name| {
        const n = sys.dupToAtLeast(src, 10) orelse {
            if (src != fd) sys.close(src);
            err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
            return error.RedirectFailed;
        };
        if (src != n) sys.close(src);
        var nbuf: [16]u8 = undefined;
        const ns = std.fmt.bufPrint(&nbuf, "{d}", .{n}) catch "10";
        sh.setVar(name, ns) catch {
            sys.close(n);
            err_out.* = try std.fmt.allocPrint(sh.allocator, "{s}: cannot allocate descriptor", .{name});
            return error.RedirectFailed;
        };
        try saved.entries.append(sh.allocator, .{ .fd = n, .copy = null });
        return;
    }

    try saveFd(sh.allocator, saved, fd);
    if (src != fd) {
        const dup_res = sys.dup2(src, fd);
        sys.close(src);
        dup_res catch {
            err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
            return error.RedirectFailed;
        };
    }
}

fn heredocFd(sh: *Shell, raw: []const u8, err_out: *?[]u8) RedirError!i32 {
    const p = sys.pipe() catch {
        err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
        return error.RedirectFailed;
    };
    if (raw.len <= pipe_safe) {
        sys.writeAll(p.w, raw) catch {};
        sys.close(p.w);
        return p.r;
    }
    const pid = sys.fork() catch {
        sys.close(p.r);
        sys.close(p.w);
        err_out.* = try sh.allocator.dupe(u8, sys.strerrorSlice(sys.errnoCode()));
        return error.RedirectFailed;
    };
    if (pid == 0) {
        sys.close(p.r);
        sys.writeAll(p.w, raw) catch {};
        sys.exitNow(0);
    }
    sys.close(p.w);
    try sh.procsubst_pids.append(sh.allocator, pid);
    return p.r;
}
