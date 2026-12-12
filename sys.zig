//! Thin wrappers over Linux/POSIX system calls used by the shell.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn __libc_current_sigrtmin() c_int;
extern "c" fn __libc_current_sigrtmax() c_int;
extern "c" fn getpwnam(name: [*:0]const u8) ?*const Passwd;
extern "c" fn getpwuid(uid: u32) ?*const Passwd;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn tcgetpgrp(fd: c_int) c_int;
extern "c" fn tcsetpgrp(fd: c_int, pgrp: c_int) c_int;
extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
extern "c" fn getpgrp() c_int;
extern "c" fn umask(mask: u32) u32;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
extern "c" fn gethostname(name: [*]u8, len: usize) c_int;
extern "c" fn alarm(seconds: c_uint) c_uint;
const c_getenv = @extern(*const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8, .{ .name = "getenv" });

pub const Passwd = extern struct {
    pw_name: ?[*:0]const u8,
    pw_passwd: ?[*:0]const u8,
    pw_uid: u32,
    pw_gid: u32,
    pw_gecos: ?[*:0]const u8,
    pw_dir: ?[*:0]const u8,
    pw_shell: ?[*:0]const u8,
};

pub fn errnoCode() i32 {
    return std.c._errno().*;
}

pub fn strerrorSlice(errnum: i32) []const u8 {
    return std.mem.span(strerror(errnum));
}

/// Looks up an environment variable, returning a borrowed slice into `environ`.
pub fn getenv(name: [:0]const u8) ?[]const u8 {
    const value = c_getenv(name.ptr) orelse return null;
    return std.mem.span(value);
}

/// Converts a slice to a NUL-terminated C string, truncating at any interior NUL.
pub fn cstr(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const end = std.mem.indexOfScalar(u8, s, 0) orelse s.len;
    return try allocator.dupeSentinel(u8, s[0..end], 0);
}

pub fn writeAll(fd: i32, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        rest = rest[@intCast(n)..];
    }
}

pub fn readSome(fd: i32, buf: []u8) !usize {
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n < 0) {
        if (posix.errno(n) == .INTR) return error.Interrupted;
        return error.ReadFailed;
    }
    return @intCast(n);
}

pub fn readToEnd(allocator: std.mem.Allocator, fd: i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(allocator);
}

pub const PipeFds = struct { r: i32, w: i32 };

pub fn pipe() !PipeFds {
    var fds: [2]i32 = undefined;
    const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (linux.errno(rc) != .SUCCESS) return error.PipeFailed;
    return .{ .r = fds[0], .w = fds[1] };
}

pub fn close(fd: i32) void {
    _ = std.c.close(fd);
}

pub fn dup2(from: i32, to: i32) !void {
    if (std.c.dup2(from, to) < 0) return error.Dup2Failed;
}

/// Duplicates `fd` to a descriptor >= 10 with CLOEXEC so saved copies never
/// collide with fds 0-9 that scripts use explicitly.
pub fn saveFd(fd: i32) ?i32 {
    const n = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 10));
    if (n < 0) return null;
    return n;
}

pub fn fdIsOpen(fd: i32) bool {
    return std.c.fcntl(fd, std.c.F.GETFD) >= 0;
}

/// Makes `fd` non-blocking (reads return EAGAIN instead of waiting).
pub fn setNonblocking(fd: i32) void {
    const fl = std.c.fcntl(fd, std.c.F.GETFL);
    if (fl < 0) return;
    var flags: std.c.O = @bitCast(@as(u32, @intCast(fl)));
    flags.NONBLOCK = true;
    _ = std.c.fcntl(fd, std.c.F.SETFL, @as(u32, @bitCast(flags)));
}

pub fn openPath(allocator: std.mem.Allocator, path: []const u8, flags: posix.O) !i32 {
    const p = try cstr(allocator, path);
    defer allocator.free(p);
    var f = flags;
    f.CLOEXEC = true;
    const fd = std.c.open(p.ptr, f, @as(posix.mode_t, 0o666));
    if (fd < 0) return error.OpenFailed;
    return fd;
}

pub fn fork() !i32 {
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    return pid;
}

pub fn getpid() i32 {
    return std.c.getpid();
}

pub fn getppid() i32 {
    return std.c.getppid();
}

pub fn exitNow(code: i32) noreturn {
    std.c._exit(code & 0xff);
}

pub fn decodeStatus(status: u32) i32 {
    if (std.c.W.IFEXITED(status)) return @intCast(std.c.W.EXITSTATUS(status));
    if (std.c.W.IFSIGNALED(status)) return 128 + @as(i32, @intCast(@backingInt(std.c.W.TERMSIG(status))));
    return 0;
}

pub fn waitPid(pid: i32) i32 {
    var status: c_int = 0;
    while (true) {
        const r = std.c.waitpid(pid, &status, 0);
        if (r < 0) {
            if (posix.errno(r) == .INTR) continue;
            return 127;
        }
        return decodeStatus(@bitCast(status));
    }
}

pub const WaitResult = struct { pid: i32, status: i32 };

pub fn tryWaitAny() ?WaitResult {
    var status: c_int = 0;
    const r = std.c.waitpid(-1, &status, std.c.W.NOHANG);
    if (r > 0) return .{ .pid = r, .status = decodeStatus(@bitCast(status)) };
    return null;
}

/// Blocks until any child exits, like `wait -n`.
pub fn waitAny() ?WaitResult {
    var status: c_int = 0;
    while (true) {
        const r = std.c.waitpid(-1, &status, 0);
        if (r < 0) {
            if (posix.errno(r) == .INTR) continue;
            return null;
        }
        return .{ .pid = r, .status = decodeStatus(@bitCast(status)) };
    }
}

/// Duplicates `fd` to the lowest free descriptor >= `min`, without CLOEXEC.
pub fn dupToAtLeast(fd: i32, min: i32) ?i32 {
    const n = std.c.fcntl(fd, std.c.F.DUPFD, min);
    if (n < 0) return null;
    return n;
}

pub fn waitpidRaw(pid: i32, flags: u32) ?struct { pid: i32, raw_status: u32 } {
    var status: c_int = 0;
    while (true) {
        const r = std.c.waitpid(pid, &status, @intCast(flags));
        if (r < 0 and posix.errno(r) == .INTR) continue;
        if (r <= 0) return null;
        return .{ .pid = r, .raw_status = @bitCast(status) };
    }
}

pub fn isattyFd(fd: i32) bool {
    return isatty(fd) == 1;
}

/// Calls execve; only returns on failure (with errno).
pub fn execve(allocator: std.mem.Allocator, path: []const u8, argv: []const []const u8, env: []const []const u8) i32 {
    const path_z = cstr(allocator, path) catch return @backingInt(posix.E.NOMEM);
    defer allocator.free(path_z);

    var argv_z = allocator.alloc([:0]u8, argv.len) catch return @backingInt(posix.E.NOMEM);
    var argv_built: usize = 0;
    defer {
        for (argv_z[0..argv_built]) |s| allocator.free(s);
        allocator.free(argv_z);
    }
    var argv_p = allocator.alloc(?[*:0]const u8, argv.len + 1) catch return @backingInt(posix.E.NOMEM);
    defer allocator.free(argv_p);
    for (argv, 0..) |a, i| {
        argv_z[i] = cstr(allocator, a) catch return @backingInt(posix.E.NOMEM);
        argv_built += 1;
        argv_p[i] = argv_z[i].ptr;
    }
    argv_p[argv.len] = null;

    var env_z = allocator.alloc([:0]u8, env.len) catch return @backingInt(posix.E.NOMEM);
    var env_built: usize = 0;
    defer {
        for (env_z[0..env_built]) |s| allocator.free(s);
        allocator.free(env_z);
    }
    var env_p = allocator.alloc(?[*:0]const u8, env.len + 1) catch return @backingInt(posix.E.NOMEM);
    defer allocator.free(env_p);
    for (env, 0..) |e, i| {
        env_z[i] = cstr(allocator, e) catch return @backingInt(posix.E.NOMEM);
        env_built += 1;
        env_p[i] = env_z[i].ptr;
    }
    env_p[env.len] = null;

    _ = std.c.execve(path_z.ptr, @ptrCast(argv_p.ptr), @ptrCast(env_p.ptr));
    return errnoCode();
}

// --- Signals ---

var pending_sigs: [65]std.atomic.Value(bool) = @splat(std.atomic.Value(bool).init(false));

fn flagHandler(sig: std.c.SIG) callconv(.c) void {
    const n: usize = @intCast(@backingInt(sig));
    if (n < pending_sigs.len) {
        pending_sigs[n].store(true, .seq_cst);
    }
}

pub fn catchSignal(sig: i32) void {
    if (sig <= 0 or sig >= 65) return;
    var sa = std.mem.zeroes(posix.Sigaction);
    sa.handler = .{ .handler = flagHandler };
    sa.flags = 0;
    posix.sigaction(@fromBackingInt(@intCast(sig)), &sa, null);
}

pub fn ignoreSignal(sig: i32) void {
    if (sig <= 0 or sig >= 65) return;
    var sa = std.mem.zeroes(posix.Sigaction);
    sa.handler = .{ .handler = posix.SIG.IGN };
    sa.flags = 0;
    posix.sigaction(@fromBackingInt(@intCast(sig)), &sa, null);
}

pub fn defaultSignal(sig: i32) void {
    if (sig <= 0 or sig >= 65) return;
    var sa = std.mem.zeroes(posix.Sigaction);
    sa.handler = .{ .handler = posix.SIG.DFL };
    sa.flags = 0;
    posix.sigaction(@fromBackingInt(@intCast(sig)), &sa, null);
}

pub fn takePending(allocator: std.mem.Allocator) ![]i32 {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(allocator);
    for (1..pending_sigs.len) |s| {
        if (pending_sigs[s].swap(false, .seq_cst)) {
            try out.append(allocator, @intCast(s));
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn takeSig(sig: i32) bool {
    if (sig < 0 or sig >= 65) return false;
    return pending_sigs[@intCast(sig)].swap(false, .seq_cst);
}

// --- Stat / filesystem helpers ---

pub fn statPath(allocator: std.mem.Allocator, path: []const u8) ?linux.Statx {
    const p = cstr(allocator, path) catch return null;
    defer allocator.free(p);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, p.ptr, 0, .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .GID = true,
        .SIZE = true,
        .INO = true,
        .MTIME = true,
        .ATIME = true,
    }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st;
}

pub fn lstatPath(allocator: std.mem.Allocator, path: []const u8) ?linux.Statx {
    const p = cstr(allocator, path) catch return null;
    defer allocator.free(p);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, p.ptr, linux.AT.SYMLINK_NOFOLLOW, .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .GID = true,
        .SIZE = true,
        .INO = true,
        .MTIME = true,
        .ATIME = true,
    }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st;
}

pub fn isDir(allocator: std.mem.Allocator, path: []const u8) bool {
    const st = statPath(allocator, path) orelse return false;
    return (st.mode & std.c.S.IFMT) == std.c.S.IFDIR;
}

pub fn isFile(allocator: std.mem.Allocator, path: []const u8) bool {
    const st = statPath(allocator, path) orelse return false;
    return (st.mode & std.c.S.IFMT) == std.c.S.IFREG;
}

pub fn isExecutable(allocator: std.mem.Allocator, path: []const u8) bool {
    const p = cstr(allocator, path) catch return false;
    defer allocator.free(p);
    if (access(p.ptr, 1) != 0) return false; // X_OK = 1
    return isFile(allocator, path);
}

pub fn accessPath(allocator: std.mem.Allocator, path: []const u8, mode: c_int) bool {
    const p = cstr(allocator, path) catch return false;
    defer allocator.free(p);
    return access(p.ptr, mode) == 0;
}

pub fn chdirPath(allocator: std.mem.Allocator, path: []const u8) !void {
    const p = try cstr(allocator, path);
    defer allocator.free(p);
    if (chdir(p.ptr) != 0) return error.ChdirFailed;
}

pub fn getcwdAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const p = getcwd(&buf, buf.len) orelse return error.GetcwdFailed;
    return try allocator.dupe(u8, std.mem.span(p));
}

pub fn setUmask(mask: u32) u32 {
    return umask(mask);
}

pub fn homeOf(allocator: std.mem.Allocator, user: []const u8) ?[]u8 {
    const name = cstr(allocator, user) catch return null;
    defer allocator.free(name);
    const pw = getpwnam(name.ptr) orelse return null;
    const dir = pw.pw_dir orelse return null;
    return allocator.dupe(u8, std.mem.span(dir)) catch null;
}

pub fn userNameOf(allocator: std.mem.Allocator, uid: u32) ?[]u8 {
    const pw = getpwuid(uid) orelse return null;
    const name = pw.pw_name orelse return null;
    return allocator.dupe(u8, std.mem.span(name)) catch null;
}

pub fn getHostname(allocator: std.mem.Allocator) ?[]u8 {
    var buf: [256]u8 = undefined;
    if (gethostname(&buf, buf.len) != 0) return null;
    buf[buf.len - 1] = 0;
    const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
    return allocator.dupe(u8, buf[0..len]) catch null;
}

pub fn geteuid() u32 {
    return std.c.geteuid();
}

pub fn getegid() u32 {
    return std.c.getegid();
}

pub fn setAlarm(seconds: u32) void {
    _ = alarm(seconds);
}

// --- Signal name/number table ---

pub const SigEntry = struct { name: []const u8, num: i32 };

pub const signals = [_]SigEntry{
    .{ .name = "HUP", .num = @backingInt(std.c.SIG.HUP) },
    .{ .name = "INT", .num = @backingInt(std.c.SIG.INT) },
    .{ .name = "QUIT", .num = @backingInt(std.c.SIG.QUIT) },
    .{ .name = "ILL", .num = @backingInt(std.c.SIG.ILL) },
    .{ .name = "TRAP", .num = @backingInt(std.c.SIG.TRAP) },
    .{ .name = "ABRT", .num = @backingInt(std.c.SIG.ABRT) },
    .{ .name = "BUS", .num = @backingInt(std.c.SIG.BUS) },
    .{ .name = "FPE", .num = @backingInt(std.c.SIG.FPE) },
    .{ .name = "KILL", .num = @backingInt(std.c.SIG.KILL) },
    .{ .name = "USR1", .num = @backingInt(std.c.SIG.USR1) },
    .{ .name = "SEGV", .num = @backingInt(std.c.SIG.SEGV) },
    .{ .name = "USR2", .num = @backingInt(std.c.SIG.USR2) },
    .{ .name = "PIPE", .num = @backingInt(std.c.SIG.PIPE) },
    .{ .name = "ALRM", .num = @backingInt(std.c.SIG.ALRM) },
    .{ .name = "TERM", .num = @backingInt(std.c.SIG.TERM) },
    .{ .name = "STKFLT", .num = @backingInt(std.c.SIG.STKFLT) },
    .{ .name = "CHLD", .num = @backingInt(std.c.SIG.CHLD) },
    .{ .name = "CONT", .num = @backingInt(std.c.SIG.CONT) },
    .{ .name = "STOP", .num = @backingInt(std.c.SIG.STOP) },
    .{ .name = "TSTP", .num = @backingInt(std.c.SIG.TSTP) },
    .{ .name = "TTIN", .num = @backingInt(std.c.SIG.TTIN) },
    .{ .name = "TTOU", .num = @backingInt(std.c.SIG.TTOU) },
    .{ .name = "URG", .num = @backingInt(std.c.SIG.URG) },
    .{ .name = "XCPU", .num = @backingInt(std.c.SIG.XCPU) },
    .{ .name = "XFSZ", .num = @backingInt(std.c.SIG.XFSZ) },
    .{ .name = "VTALRM", .num = @backingInt(std.c.SIG.VTALRM) },
    .{ .name = "PROF", .num = @backingInt(std.c.SIG.PROF) },
    .{ .name = "WINCH", .num = @backingInt(std.c.SIG.WINCH) },
    .{ .name = "IO", .num = @backingInt(std.c.SIG.IO) },
    .{ .name = "PWR", .num = @backingInt(std.c.SIG.PWR) },
    .{ .name = "SYS", .num = @backingInt(std.c.SIG.SYS) },
};

pub fn realtimeSec() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

pub fn realtimeMicros() struct { sec: i64, usec: i64 } {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return .{ .sec = @intCast(ts.sec), .usec = @intCast(@divTrunc(@as(i64, ts.nsec), 1000)) };
}

/// Nanoseconds from a monotonic clock, for measuring command duration.
pub fn monotonicNanos() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

/// A random 32-bit value for `$RANDOM` and `$SRANDOM`.
pub fn randomU32() u32 {
    var buf: [4]u8 = undefined;
    const rc = std.os.linux.getrandom(&buf, buf.len, 0);
    if (@as(isize, @bitCast(rc)) == 4) {
        return std.mem.readInt(u32, &buf, .little);
    }
    // The syscall is unavailable on very old kernels: mix the clock and pid
    // rather than returning a constant.
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const mixed: u64 = @as(u64, @intCast(ts.nsec)) *% 6364136223846793005 +%
        @as(u64, @intCast(getpid()));
    return @truncate(mixed >> 16);
}

pub fn realtimeRange() struct { lo: i32, hi: i32 } {
    return .{ .lo = __libc_current_sigrtmin(), .hi = __libc_current_sigrtmax() };
}

pub fn signalNumber(name: []const u8) ?i32 {
    const rt = realtimeRange();
    if (std.fmt.parseInt(i32, name, 10)) |n| {
        return if (n >= 0 and n <= rt.hi) n else null;
    } else |_| {}

    var upper_buf: [32]u8 = undefined;
    if (name.len > upper_buf.len) return null;
    for (name, 0..) |c, i| upper_buf[i] = std.ascii.toUpper(c);
    var bare = upper_buf[0..name.len];
    if (std.mem.startsWith(u8, bare, "SIG")) bare = bare[3..];

    if (std.mem.startsWith(u8, bare, "RTMIN")) {
        const rest = bare[5..];
        if (rest.len == 0) return rt.lo;
        if (rest[0] != '+') return null;
        const k = std.fmt.parseInt(i32, rest[1..], 10) catch return null;
        return if (k >= 0 and rt.lo + k <= rt.hi) rt.lo + k else null;
    }
    if (std.mem.startsWith(u8, bare, "RTMAX")) {
        const rest = bare[5..];
        if (rest.len == 0) return rt.hi;
        if (rest[0] != '-') return null;
        const k = std.fmt.parseInt(i32, rest[1..], 10) catch return null;
        return if (k >= 0 and rt.hi - k >= rt.lo) rt.hi - k else null;
    }
    for (signals) |s| {
        if (std.mem.eql(u8, s.name, bare)) return s.num;
    }
    return null;
}

pub fn signalName(allocator: std.mem.Allocator, n: i32) !?[]u8 {
    for (signals) |s| {
        if (s.num == n) return try allocator.dupe(u8, s.name);
    }
    const rt = realtimeRange();
    if (n < rt.lo or n > rt.hi) return null;
    if (n == rt.lo) return try allocator.dupe(u8, "RTMIN");
    if (n == rt.hi) return try allocator.dupe(u8, "RTMAX");
    if (n - rt.lo <= @divTrunc(rt.hi - rt.lo, 2)) {
        return try std.fmt.allocPrint(allocator, "RTMIN+{d}", .{n - rt.lo});
    }
    return try std.fmt.allocPrint(allocator, "RTMAX-{d}", .{rt.hi - n});
}

pub const OwnedSig = struct { name: []u8, num: i32 };

pub fn allSignals(allocator: std.mem.Allocator) ![]OwnedSig {
    var list: std.ArrayList(OwnedSig) = .empty;
    errdefer {
        for (list.items) |it| allocator.free(it.name);
        list.deinit(allocator);
    }
    for (signals) |s| {
        try list.append(allocator, .{ .name = try allocator.dupe(u8, s.name), .num = s.num });
    }
    const rt = realtimeRange();
    var n = rt.lo;
    while (n <= rt.hi) : (n += 1) {
        if (try signalName(allocator, n)) |name| {
            try list.append(allocator, .{ .name = name, .num = n });
        }
    }
    std.mem.sort(OwnedSig, list.items, {}, struct {
        fn lessThan(_: void, a: OwnedSig, b: OwnedSig) bool {
            return a.num < b.num;
        }
    }.lessThan);
    return try list.toOwnedSlice(allocator);
}

// --- Job control / process groups / terminal ---

pub fn killPid(pid: i32, sig: i32) !void {
    if (std.c.kill(pid, @fromBackingInt(@intCast(sig))) < 0) return error.KillFailed;
}

pub fn pidAlive(pid: i32) bool {
    if (std.c.kill(pid, @fromBackingInt(0)) == 0) return true;
    return errnoCode() != @backingInt(posix.E.SRCH);
}

pub fn setPgid(pid: i32, pgid: i32) void {
    _ = setpgid(pid, pgid);
}

pub fn getPgrp() i32 {
    return getpgrp();
}

pub fn tcGetPgrp(fd: i32) i32 {
    return tcgetpgrp(fd);
}

pub fn tcSetPgrp(fd: i32, pgid: i32) void {
    _ = tcsetpgrp(fd, pgid);
}

// Use the kernel's TCGETS/TCSETS ioctls directly instead of libc's
// tcgetattr/tcsetattr. Zig's `posix.termios` is the kernel UAPI layout
// (NCCS = 19), while glibc's tcgetattr converts to and writes a larger
// userspace struct (NCCS = 32), overflowing the 44-byte buffer and
// smashing the stack canary in optimized builds. musl happens to pass the
// pointer straight to the kernel, which is why only glibc builds crashed.
pub fn tcGetAttr(fd: i32) ?posix.termios {
    var t: posix.termios = undefined;
    if (linux.errno(linux.tcgetattr(fd, &t)) != .SUCCESS) return null;
    return t;
}

pub fn tcSetAttr(fd: i32, t: posix.termios) void {
    _ = linux.tcsetattr(fd, .DRAIN, &t);
}
