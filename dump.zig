//! `flesh --dump-history [file]`: prints the binary history log record by record.

const std = @import("std");
const history_mod = @import("history.zig");
const sys = @import("sys.zig");

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timep: *const i64, result: *Tm) ?*Tm;

pub fn dumpHistory(allocator: std.mem.Allocator, opt_path: ?[]const u8) i32 {
    const path: []u8 = if (opt_path) |p|
        allocator.dupe(u8, p) catch return 1
    else
        (history_mod.History.defaultPath(allocator) catch null) orelse {
            sys.writeAll(2, "flesh: --dump-history: no file given and HOME is not set\n") catch {};
            return 2;
        };
    defer allocator.free(path);

    const fd = sys.openPath(allocator, path, .{ .ACCMODE = .RDONLY }) catch {
        const msg = std.fmt.allocPrint(allocator, "flesh: {s}: {s}\n", .{ path, sys.strerrorSlice(sys.errnoCode()) }) catch return 1;
        defer allocator.free(msg);
        sys.writeAll(2, msg) catch {};
        return 1;
    };
    const data = blk: {
        defer sys.close(fd);
        break :blk sys.readToEnd(allocator, fd) catch return 1;
    };
    defer allocator.free(data);

    const res = history_mod.scan(allocator, data, 0) catch return 1;
    defer {
        for (res.items) |it| it.deinit(allocator);
        allocator.free(res.items);
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const hdr = std.fmt.allocPrint(allocator, "# {s} ({d} bytes)\n# offset\ttime\tduration\tstatus\tsession\tcwd\tcommand\n", .{ path, data.len }) catch return 1;
    defer allocator.free(hdr);
    out.appendSlice(allocator, hdr) catch return 1;

    var good: usize = 0;
    var bad: usize = 0;
    for (res.items) |item| {
        switch (item) {
            .record => |r| {
                good += 1;
                var tbuf: [32]u8 = undefined;
                const ts = formatTime(&tbuf, r.entry.time);
                const cwd_esc = escapeCol(allocator, r.entry.cwd) catch return 1;
                defer allocator.free(cwd_esc);
                const cmd_esc = escapeCol(allocator, r.entry.command) catch return 1;
                defer allocator.free(cmd_esc);
                const line = std.fmt.allocPrint(allocator, "{d}\t{s}\t{d}.{d:0>3}s\t{d}\t{d}\t{s}\t{s}\n", .{
                    r.offset,
                    ts,
                    r.entry.duration_ms / 1000,
                    r.entry.duration_ms % 1000,
                    r.entry.status,
                    r.entry.session,
                    cwd_esc,
                    cmd_esc,
                }) catch return 1;
                defer allocator.free(line);
                out.appendSlice(allocator, line) catch return 1;
            },
            .bad_checksum => |bc| {
                bad += 1;
                const line = std.fmt.allocPrint(allocator, "{d}\t! checksum mismatch, {d} bytes skipped\n", .{ bc.offset, bc.len }) catch return 1;
                defer allocator.free(line);
                out.appendSlice(allocator, line) catch return 1;
            },
            .bad_payload => |bp| {
                bad += 1;
                const line = std.fmt.allocPrint(allocator, "{d}\t! unreadable fields, {d} bytes skipped\n", .{ bp.offset, bp.len }) catch return 1;
                defer allocator.free(line);
                out.appendSlice(allocator, line) catch return 1;
            },
            .corrupt => |co| {
                bad += 1;
                const line = std.fmt.allocPrint(allocator, "{d}\t! impossible record length, last {d} bytes unreadable\n", .{ co.offset, co.remaining }) catch return 1;
                defer allocator.free(line);
                out.appendSlice(allocator, line) catch return 1;
            },
            .partial => |pa| {
                const line = std.fmt.allocPrint(allocator, "{d}\t! incomplete record ({d} of {d} bytes), probably still being written\n", .{ pa.offset, pa.have, pa.need }) catch return 1;
                defer allocator.free(line);
                out.appendSlice(allocator, line) catch return 1;
            },
            .not_history => {
                const msg = std.fmt.allocPrint(allocator, "{s}: not a flesh history log (wrong header)\n", .{path}) catch return 1;
                defer allocator.free(msg);
                sys.writeAll(1, msg) catch {};
                return 1;
            },
        }
    }

    const ftr = std.fmt.allocPrint(allocator, "# {d} records, {d} damaged\n", .{ good, bad }) catch return 1;
    defer allocator.free(ftr);
    out.appendSlice(allocator, ftr) catch return 1;
    sys.writeAll(1, out.items) catch {};
    return if (bad > 0) 1 else 0;
}

fn escapeCol(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            else => try out.append(allocator, c),
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn formatTime(buf: *[32]u8, t: i64) []const u8 {
    var tm = std.mem.zeroes(Tm);
    _ = localtime_r(&t, &tm);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.tm_year + 1900)),
        @as(u32, @intCast(tm.tm_mon + 1)),
        @as(u32, @intCast(tm.tm_mday)),
        @as(u32, @intCast(tm.tm_hour)),
        @as(u32, @intCast(tm.tm_min)),
        @as(u32, @intCast(tm.tm_sec)),
    }) catch "0000-00-00 00:00:00";
}
