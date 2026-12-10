//! Command history shared live between all running shells.
//!
//! Default storage is flesh's own append-only binary log (little-endian):
//!   header:  "FLESHHI\x01"
//!   record:  u32 payload length, u32 CRC-32 of payload, payload
//!   payload: i64 unix time, u32 duration ms, i32 exit status, u32 session,
//!            u32 length + directory bytes, u32 length + command bytes
//!
//! With `HISTFILE` set, a plain text file is used instead.

const std = @import("std");
const posix = std.posix;
const crc = @import("crc.zig");

pub const magic = "FLESHHI\x01";
const max_record: usize = 1 << 20;
const compact_at: u64 = 4 << 20;
const keep_limit: usize = 20_000;
const memory_limit: usize = 100_000;

pub const Entry = struct {
    command: []u8,
    time: i64,
    duration_ms: u32,
    status: i32,
    session: u32,
    cwd: []u8,

    pub fn clone(self: Entry, allocator: std.mem.Allocator) !Entry {
        const cmd = try allocator.dupe(u8, self.command);
        errdefer allocator.free(cmd);
        const cwd = try allocator.dupe(u8, self.cwd);
        return .{
            .command = cmd,
            .time = self.time,
            .duration_ms = self.duration_ms,
            .status = self.status,
            .session = self.session,
            .cwd = cwd,
        };
    }

    pub fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
        allocator.free(self.cwd);
    }
};

pub const Format = enum {
    binary,
    text,
};

pub const Item = union(enum) {
    record: struct { offset: u64, entry: Entry },
    bad_checksum: struct { offset: u64, len: usize },
    bad_payload: struct { offset: u64, len: usize },
    corrupt: struct { offset: u64, remaining: usize },
    partial: struct { offset: u64, have: usize, need: usize },
    not_history,

    pub fn deinit(self: Item, allocator: std.mem.Allocator) void {
        switch (self) {
            .record => |r| r.entry.deinit(allocator),
            else => {},
        }
    }
};

pub const History = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    format: Format,
    entries: std.ArrayList(Entry) = .empty,
    commands: std.ArrayList([]u8) = .empty,
    offset: u64 = 0,
    inode: u64 = 0,

    pub fn defaultPath(allocator: std.mem.Allocator) !?[]u8 {
        if (getEnvSlice("XDG_DATA_HOME")) |d| {
            if (d.len > 0 and d[0] == '/') {
                return try std.fs.path.join(allocator, &.{ d, "flesh", "history" });
            }
        }
        const home = getEnvSlice("HOME") orelse return null;
        return try std.fs.path.join(allocator, &.{ home, ".local", "share", "flesh", "history" });
    }

    pub fn open(allocator: std.mem.Allocator, path: []const u8, format: Format) !History {
        if (std.fs.path.dirname(path)) |dir| {
            try mkdirAll(allocator, dir);
        }
        const path_owned = try allocator.dupe(u8, path);
        errdefer allocator.free(path_owned);

        var h: History = .{
            .allocator = allocator,
            .path = path_owned,
            .format = format,
        };
        errdefer h.deinit();

        const fd = try openFile(allocator, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
        const size = fileSize(fd);
        _ = std.c.close(fd);

        if (format == .binary and size > compact_at) {
            h.compact(false) catch {};
        }
        h.sync();
        return h;
    }

    pub fn deinit(self: *History) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        for (self.commands.items) |c| self.allocator.free(c);
        self.commands.deinit(self.allocator);
        self.allocator.free(self.path);
    }

    pub fn pathSlice(self: *const History) []const u8 {
        return self.path;
    }

    pub fn commandList(self: *const History) []const []u8 {
        return self.commands.items;
    }

    pub fn entryList(self: *const History) []const Entry {
        return self.entries.items;
    }

    /// Picks up commands other shells added since the last call.
    pub fn sync(self: *History) void {
        const fd = openFile(self.allocator, self.path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return;
        defer _ = std.c.close(fd);

        const st = fstatFd(fd) orelse return;
        const ino: u64 = @intCast(st.ino);
        const len: u64 = @intCast(st.size);

        if (ino != self.inode or len < self.offset) {
            self.inode = ino;
            self.offset = 0;
            self.clearView();
        }
        if (len == self.offset) return;

        if (std.c.lseek(fd, @intCast(self.offset), std.c.SEEK.SET) < 0) return;

        const data = readAllFd(self.allocator, fd) catch return;
        defer self.allocator.free(data);

        const decoded = switch (self.format) {
            .binary => decode(self.allocator, data, self.offset == 0) catch return,
            .text => decodeText(self.allocator, data) catch return,
        };
        defer self.allocator.free(decoded.entries);

        self.offset += decoded.used;
        for (decoded.entries) |e| {
            self.remember(e) catch {
                e.deinit(self.allocator);
            };
        }
    }

    fn remember(self: *History, e: Entry) !void {
        errdefer e.deinit(self.allocator);
        // Remove previous duplicate command so latest use decides order.
        var idx = self.commands.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, self.commands.items[idx], e.command)) {
                const old = self.commands.orderedRemove(idx);
                self.allocator.free(old);
                break;
            }
        }
        const cmd_dup = try self.allocator.dupe(u8, e.command);
        errdefer self.allocator.free(cmd_dup);
        try self.commands.append(self.allocator, cmd_dup);
        try self.entries.append(self.allocator, e);
        if (self.entries.items.len > memory_limit) {
            const drop_n = memory_limit / 10;
            for (self.entries.items[0..drop_n]) |old| old.deinit(self.allocator);
            std.mem.copyForwards(Entry, self.entries.items[0 .. self.entries.items.len - drop_n], self.entries.items[drop_n..]);
            self.entries.shrinkRetainingCapacity(self.entries.items.len - drop_n);
        }
    }

    /// Keeps at most `n` entries in memory, dropping the oldest. The on-disk
    /// log is append-only, so old lines stay available to `history`.
    pub fn trimTo(self: *History, n: usize) void {
        while (self.entries.items.len > n) {
            var e = self.entries.orderedRemove(0);
            e.deinit(self.allocator);
            if (self.commands.items.len > 0) {
                const c = self.commands.orderedRemove(0);
                self.allocator.free(c);
            }
        }
    }

    /// Appends a command to the shared file and to this session.
    /// Does not take ownership of `command` or `cwd`.
    pub fn add(
        self: *History,
        command: []const u8,
        cwd: []const u8,
        time: i64,
        duration_ms: u32,
        status: i32,
        session: u32,
    ) !void {
        if (std.mem.trim(u8, command, " \t\r\n").len == 0) return;

        var lk = try self.lock();
        defer lk.deinit();

        const fd = try openFile(self.allocator, self.path, .{ .ACCMODE = .WRONLY, .APPEND = true, .CLOEXEC = true }, 0o600);
        defer _ = std.c.close(fd);

        self.sync();

        const st = fstatFd(fd) orelse return error.StatFailed;
        const len: u64 = @intCast(st.size);
        const ino: u64 = @intCast(st.ino);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);

        const tmp_entry: Entry = .{
            .command = @constCast(command),
            .time = time,
            .duration_ms = duration_ms,
            .status = status,
            .session = session,
            .cwd = @constCast(cwd),
        };

        switch (self.format) {
            .binary => {
                if (len == 0) try bytes.appendSlice(self.allocator, magic);
                const enc = try encode(self.allocator, tmp_entry);
                defer self.allocator.free(enc);
                try bytes.appendSlice(self.allocator, enc);
            },
            .text => {
                try bytes.appendSlice(self.allocator, command);
                try bytes.append(self.allocator, '\n');
            },
        }

        try writeAllFd(fd, bytes.items);

        if (self.inode == ino and self.offset == len) {
            self.offset += bytes.items.len;
            if (self.format == .text) {
                var it = std.mem.splitScalar(u8, command, '\n');
                while (it.next()) |line| {
                    const trimmed = std.mem.trimEnd(u8, line, "\r");
                    const owned = try (Entry{
                        .command = @constCast(trimmed),
                        .time = time,
                        .duration_ms = duration_ms,
                        .status = status,
                        .session = session,
                        .cwd = @constCast(cwd),
                    }).clone(self.allocator);
                    try self.remember(owned);
                }
            } else {
                const owned = try tmp_entry.clone(self.allocator);
                try self.remember(owned);
            }
        }
    }

    pub fn clearView(self: *History) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        for (self.commands.items) |c| self.allocator.free(c);
        self.commands.clearRetainingCapacity();
    }

    fn lock(self: *const History) !Lock {
        const lock_path = switch (self.format) {
            .binary => try std.fmt.allocPrint(self.allocator, "{s}.lock", .{self.path}),
            .text => try self.allocator.dupe(u8, self.path),
        };
        defer self.allocator.free(lock_path);

        const fd = try openFile(self.allocator, lock_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
        return Lock.init(fd);
    }

    pub fn compact(self: *History, force: bool) !void {
        var lk = try self.lock();
        defer lk.deinit();

        const fd = try openFile(self.allocator, self.path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const data = blk: {
            defer _ = std.c.close(fd);
            break :blk try readAllFd(self.allocator, fd);
        };
        defer self.allocator.free(data);

        if (!force and data.len <= compact_at) return;

        const decoded = try decode(self.allocator, data, true);
        defer {
            for (decoded.entries) |e| e.deinit(self.allocator);
            self.allocator.free(decoded.entries);
        }

        var last: std.StringHashMapUnmanaged(usize) = .empty;
        defer last.deinit(self.allocator);
        for (decoded.entries, 0..) |e, i| {
            try last.put(self.allocator, e.command, i);
        }

        var keep: std.ArrayList(usize) = .empty;
        defer keep.deinit(self.allocator);
        var vit = last.valueIterator();
        while (vit.next()) |idx_ptr| {
            try keep.append(self.allocator, idx_ptr.*);
        }
        std.mem.sort(usize, keep.items, {}, std.sort.asc(usize));

        const start = if (keep.items.len > keep_limit) keep.items.len - keep_limit else 0;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, magic);
        for (keep.items[start..]) |i| {
            const enc = try encode(self.allocator, decoded.entries[i]);
            defer self.allocator.free(enc);
            try out.appendSlice(self.allocator, enc);
        }

        const pid = std.c.getpid();
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp.{d}", .{ self.path, pid });
        defer self.allocator.free(tmp_path);

        {
            const tfd = try openFile(self.allocator, tmp_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
            defer _ = std.c.close(tfd);
            try writeAllFd(tfd, out.items);
            _ = std.c.fsync(tfd);
        }

        const tmp_z = try self.allocator.dupeSentinel(u8, tmp_path, 0);
        defer self.allocator.free(tmp_z);
        const dst_z = try self.allocator.dupeSentinel(u8, self.path, 0);
        defer self.allocator.free(dst_z);
        if (std.c.rename(tmp_z.ptr, dst_z.ptr) != 0) return error.RenameFailed;

        if (std.fs.path.dirname(self.path)) |dir| {
            if (openFile(self.allocator, dir, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) |dfd| {
                defer _ = std.c.close(dfd);
                _ = std.c.fsync(dfd);
            } else |_| {}
        }
    }

    /// Best completion for `prefix` from history, preferring same cwd, success, recency.
    /// Caller owns returned slice.
    pub fn suggest(self: *const History, allocator: std.mem.Allocator, prefix: []const u8, cwd: []const u8) !?[]u8 {
        if (prefix.len == 0 or std.mem.indexOfScalar(u8, prefix, '\n') != null) return null;

        const Score = struct { score: i64, first_seen: usize };
        var scores: std.StringHashMapUnmanaged(Score) = .empty;
        defer scores.deinit(allocator);

        var seen: usize = 0;
        var idx = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            const e = self.entries.items[idx];
            if (!std.mem.startsWith(u8, e.command, prefix) or
                e.command.len == prefix.len or
                std.mem.indexOfScalar(u8, e.command, '\n') != null)
            {
                continue;
            }
            seen += 1;
            if (seen > 500) break;

            var s: i64 = 0;
            if (e.cwd.len > 0 and std.mem.eql(u8, e.cwd, cwd)) s += 4;
            if (e.status == 0) {
                s += 2;
            } else if (e.status != 130) {
                s -= 4;
            }
            const gop = try scores.getOrPut(allocator, e.command);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .score = 0, .first_seen = seen };
            }
            gop.value_ptr.score += s + 1;
        }

        const Candidate = struct { cmd: []const u8, rank: i64, first_seen: usize };
        var ranked: std.ArrayList(Candidate) = .empty;
        defer ranked.deinit(allocator);

        var it = scores.iterator();
        while (it.next()) |kv| {
            const v = kv.value_ptr.*;
            try ranked.append(allocator, .{
                .cmd = kv.key_ptr.*,
                .rank = v.score - @divTrunc(@as(i64, @intCast(v.first_seen)), 25),
                .first_seen = v.first_seen,
            });
        }

        std.mem.sort(Candidate, ranked.items, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                if (a.rank != b.rank) return a.rank > b.rank;
                return a.first_seen < b.first_seen;
            }
        }.lessThan);

        for (ranked.items) |cand| {
            if (try fitsCwd(allocator, cand.cmd, cwd)) {
                return try allocator.dupe(u8, cand.cmd);
            }
        }
        return null;
    }
    fn eventWords(cmd: []const u8) std.mem.TokenIterator(u8, .any) {
        return std.mem.tokenizeAny(u8, cmd, " \t\n");
    }

    pub fn expand(self: *const History, allocator: std.mem.Allocator, line: []const u8) error{OutOfMemory}!ExpandResult {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        const cmds = self.commands.items;
        const last = if (cmds.len > 0) cmds[cmds.len - 1] else "";

        var in_single = false;
        var in_double = false;
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (c == '\\' and !in_single and i + 1 < line.len) {
                try out.append(allocator, '\\');
                try out.append(allocator, line[i + 1]);
                i += 2;
                continue;
            }
            if (c == '\'' and !in_double) {
                in_single = !in_single;
                try out.append(allocator, c);
                i += 1;
                continue;
            }
            if (c == '"' and !in_single) {
                in_double = !in_double;
                try out.append(allocator, c);
                i += 1;
                continue;
            }
            if (c != '!' or in_single) {
                try out.append(allocator, c);
                i += 1;
                continue;
            }
            if (i + 1 >= line.len) {
                try out.append(allocator, '!');
                i += 1;
                continue;
            }
            const n = line[i + 1];
            switch (n) {
                ' ', '\t', '\n', '=', '(' => {
                    try out.append(allocator, '!');
                    i += 1;
                },
                '!' => {
                    if (last.len == 0) {
                        out.deinit(allocator);
                        return .{ .not_found = line[i .. i + 2] };
                    }
                    try out.appendSlice(allocator, last);
                    i += 2;
                },
                '$', '^' => {
                    if (last.len == 0) {
                        out.deinit(allocator);
                        return .{ .not_found = line[i .. i + 2] };
                    }
                    var it = eventWords(last);
                    var word: []const u8 = it.next() orelse "";
                    if (n == '$') {
                        while (it.next()) |w| word = w;
                    } else if (it.next()) |w| {
                        word = w;
                    }
                    try out.appendSlice(allocator, word);
                    i += 2;
                },
                '*' => {
                    var it = eventWords(last);
                    _ = it.next();
                    var first = true;
                    while (it.next()) |w| {
                        if (!first) try out.append(allocator, ' ');
                        first = false;
                        try out.appendSlice(allocator, w);
                    }
                    i += 2;
                },
                '-' => {
                    var j = i + 2;
                    while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
                    const num = std.fmt.parseInt(usize, line[i + 2 .. j], 10) catch 0;
                    if (num == 0 or num > cmds.len) {
                        out.deinit(allocator);
                        return .{ .not_found = line[i..j] };
                    }
                    try out.appendSlice(allocator, cmds[cmds.len - num]);
                    i = j;
                },
                '?' => {
                    const close = std.mem.indexOfScalarPos(u8, line, i + 2, '?') orelse {
                        out.deinit(allocator);
                        return .{ .not_found = line[i..] };
                    };
                    const needle = line[i + 2 .. close];
                    var found: ?[]const u8 = null;
                    var k = cmds.len;
                    while (k > 0) {
                        k -= 1;
                        if (std.mem.indexOf(u8, cmds[k], needle) != null) {
                            found = cmds[k];
                            break;
                        }
                    }
                    try out.appendSlice(allocator, found orelse {
                        out.deinit(allocator);
                        return .{ .not_found = line[i .. close + 1] };
                    });
                    i = close + 1;
                },
                else => {
                    var j = i + 1;
                    if (std.ascii.isDigit(n)) {
                        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
                        const num = std.fmt.parseInt(usize, line[i + 1 .. j], 10) catch 0;
                        if (num == 0 or num > cmds.len) {
                            out.deinit(allocator);
                            return .{ .not_found = line[i..j] };
                        }
                        try out.appendSlice(allocator, cmds[num - 1]);
                    } else {
                        while (j < line.len) : (j += 1) {
                            const d = line[j];
                            if (d == ':' or d == '=' or d == '(' or d == ' ' or d == '\t' or d == '\n' or d == '"' or d == '\'') break;
                        }
                        const prefix = line[i + 1 .. j];
                        var found: ?[]const u8 = null;
                        var k = cmds.len;
                        while (k > 0) {
                            k -= 1;
                            if (std.mem.startsWith(u8, cmds[k], prefix)) {
                                found = cmds[k];
                                break;
                            }
                        }
                        try out.appendSlice(allocator, found orelse {
                            out.deinit(allocator);
                            return .{ .not_found = line[i..j] };
                        });
                    }
                    i = j;
                },
            }
        }
        return .{ .expanded = try out.toOwnedSlice(allocator) };
    }

    pub const ExpandResult = union(enum) {
        expanded: []u8,
        not_found: []const u8,
    };
};

fn fitsCwd(allocator: std.mem.Allocator, cmd: []const u8, cwd: []const u8) !bool {
    if (cwd.len == 0) return true;
    if (!isDirPath(allocator, cwd)) return true;

    var cur_dir = try allocator.dupe(u8, cwd);
    defer allocator.free(cur_dir);

    var rest = cmd;
    while (true) {
        const parsed = try nextCommandWords(allocator, rest);
        defer {
            for (parsed.words) |w| allocator.free(w);
            allocator.free(parsed.words);
        }
        var i: usize = 0;
        while (i < parsed.words.len and isAssignmentWord(parsed.words[i])) : (i += 1) {}
        if (i >= parsed.words.len) return true;
        const first = parsed.words[i];

        if ((std.mem.startsWith(u8, first, "./") or std.mem.startsWith(u8, first, "../")) and isLiteralPath(first)) {
            const joined = try std.fs.path.join(allocator, &.{ cur_dir, first });
            defer allocator.free(joined);
            return pathExists(allocator, joined);
        }
        if (std.mem.eql(u8, first, "cd") or std.mem.eql(u8, first, "pushd")) {
            var j = i + 1;
            while (j < parsed.words.len) {
                const w = parsed.words[j];
                if (std.mem.eql(u8, w, "--")) {
                    j += 1;
                    break;
                }
                if (std.mem.eql(u8, w, "-L") or std.mem.eql(u8, w, "-P")) {
                    j += 1;
                    continue;
                }
                break;
            }
            if (j < parsed.words.len) {
                const target = parsed.words[j];
                if (target.len > 0 and
                    !std.mem.eql(u8, target, "-") and
                    target[0] != '/' and
                    target[0] != '~' and
                    isLiteralPath(target))
                {
                    const next_dir = try std.fs.path.join(allocator, &.{ cur_dir, target });
                    if (!isDirPath(allocator, next_dir)) {
                        allocator.free(next_dir);
                        return false;
                    }
                    if (parsed.next) |tail| {
                        allocator.free(cur_dir);
                        cur_dir = next_dir;
                        rest = tail;
                        continue;
                    }
                    allocator.free(next_dir);
                }
            }
            return true;
        }
        return true;
    }
}

fn isLiteralPath(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            '$', '`', '*', '?', '[', '{' => return false,
            else => {},
        }
    }
    return true;
}

fn isAssignmentWord(w: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    const name = w[0..eq];
    if (name.len == 0) return false;
    if (name[0] != '_' and !std.ascii.isAlphabetic(name[0])) return false;
    for (name[1..]) |c| {
        if (c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

const CommandWords = struct {
    words: [][]u8,
    next: ?[]const u8,
};

fn nextCommandWords(allocator: std.mem.Allocator, cmd: []const u8) !CommandWords {
    var words: std.ArrayList([]u8) = .empty;
    errdefer {
        for (words.items) |w| allocator.free(w);
        words.deinit(allocator);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);

    var in_word = false;
    var next: ?[]const u8 = null;
    var i: usize = 0;
    while (i < cmd.len) {
        const c = cmd[i];
        switch (c) {
            ' ', '\t' => {
                if (in_word) {
                    try words.append(allocator, try cur.toOwnedSlice(allocator));
                    in_word = false;
                }
                i += 1;
            },
            ';' => {
                next = cmd[i + 1 ..];
                break;
            },
            '&' => {
                if (i + 1 < cmd.len and cmd[i + 1] == '&') {
                    next = cmd[i + 2 ..];
                }
                break;
            },
            '|', '<', '>' => break,
            '\\' => {
                in_word = true;
                i += 1;
                if (i < cmd.len) {
                    try cur.append(allocator, cmd[i]);
                    i += 1;
                }
            },
            '\'' => {
                in_word = true;
                i += 1;
                while (i < cmd.len) {
                    if (cmd[i] == '\'') {
                        i += 1;
                        break;
                    }
                    try cur.append(allocator, cmd[i]);
                    i += 1;
                }
            },
            '"' => {
                in_word = true;
                i += 1;
                while (i < cmd.len) {
                    if (cmd[i] == '"') {
                        i += 1;
                        break;
                    }
                    if (cmd[i] == '\\' and i + 1 < cmd.len) {
                        i += 1;
                        try cur.append(allocator, cmd[i]);
                        i += 1;
                    } else {
                        try cur.append(allocator, cmd[i]);
                        i += 1;
                    }
                }
            },
            else => {
                in_word = true;
                try cur.append(allocator, c);
                i += 1;
            },
        }
    }
    if (in_word) {
        try words.append(allocator, try cur.toOwnedSlice(allocator));
    }
    return .{ .words = try words.toOwnedSlice(allocator), .next = next };
}

const Lock = struct {
    fd: posix.fd_t,

    fn init(fd: posix.fd_t) Lock {
        while (true) {
            const r = std.c.flock(fd, std.c.LOCK.EX);
            if (r == 0 or posix.errno(r) != .INTR) break;
        }
        return .{ .fd = fd };
    }

    fn deinit(self: *Lock) void {
        _ = std.c.flock(self.fd, std.c.LOCK.UN);
        _ = std.c.close(self.fd);
    }
};

fn putBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), b: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(b.len), .little);
    try out.appendSlice(allocator, &len_buf);
    try out.appendSlice(allocator, b);
}

pub fn encode(allocator: std.mem.Allocator, e: Entry) ![]u8 {
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(allocator);
    try p.ensureTotalCapacity(allocator, 32 + e.cwd.len + e.command.len);

    var buf8: [8]u8 = undefined;
    var buf4: [4]u8 = undefined;

    std.mem.writeInt(i64, &buf8, e.time, .little);
    try p.appendSlice(allocator, &buf8);
    std.mem.writeInt(u32, &buf4, e.duration_ms, .little);
    try p.appendSlice(allocator, &buf4);
    std.mem.writeInt(i32, &buf4, e.status, .little);
    try p.appendSlice(allocator, &buf4);
    std.mem.writeInt(u32, &buf4, e.session, .little);
    try p.appendSlice(allocator, &buf4);
    try putBytes(allocator, &p, e.cwd);
    try putBytes(allocator, &p, e.command);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 8 + p.items.len);

    std.mem.writeInt(u32, &buf4, @intCast(p.items.len), .little);
    try out.appendSlice(allocator, &buf4);
    std.mem.writeInt(u32, &buf4, crc.crc32(p.items), .little);
    try out.appendSlice(allocator, &buf4);
    try out.appendSlice(allocator, p.items);
    return try out.toOwnedSlice(allocator);
}

const Cursor = struct {
    d: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, n: usize) ?[]const u8 {
        if (n > self.d.len - self.pos) return null;
        const s = self.d[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn readU32(self: *Cursor) ?u32 {
        const s = self.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }
    fn readI32(self: *Cursor) ?i32 {
        const s = self.take(4) orelse return null;
        return std.mem.readInt(i32, s[0..4], .little);
    }
    fn readI64(self: *Cursor) ?i64 {
        const s = self.take(8) orelse return null;
        return std.mem.readInt(i64, s[0..8], .little);
    }
    fn readString(self: *Cursor, allocator: std.mem.Allocator) !?[]u8 {
        const n = self.readU32() orelse return null;
        const s = self.take(n) orelse return null;
        return try allocator.dupe(u8, s);
    }
};

fn decodePayload(allocator: std.mem.Allocator, p: []const u8) !?Entry {
    var c: Cursor = .{ .d = p };
    const time = c.readI64() orelse return null;
    const duration_ms = c.readU32() orelse return null;
    const status = c.readI32() orelse return null;
    const session = c.readU32() orelse return null;
    const cwd = (try c.readString(allocator)) orelse return null;
    errdefer allocator.free(cwd);
    const command = (try c.readString(allocator)) orelse {
        allocator.free(cwd);
        return null;
    };
    return .{
        .time = time,
        .duration_ms = duration_ms,
        .status = status,
        .session = session,
        .cwd = cwd,
        .command = command,
    };
}

pub const ScanResult = struct {
    items: []Item,
    used: usize,
};

pub fn scan(allocator: std.mem.Allocator, data: []const u8, base: u64) !ScanResult {
    var pos: usize = 0;
    var out: std.ArrayList(Item) = .empty;
    errdefer {
        for (out.items) |it| it.deinit(allocator);
        out.deinit(allocator);
    }

    if (base == 0) {
        if (data.len < magic.len) {
            return .{ .items = try out.toOwnedSlice(allocator), .used = 0 };
        }
        if (!std.mem.eql(u8, data[0..magic.len], magic)) {
            try out.append(allocator, .not_history);
            return .{ .items = try out.toOwnedSlice(allocator), .used = data.len };
        }
        pos = magic.len;
    }

    while (pos + 8 <= data.len) {
        const offset = base + pos;
        const len: usize = std.mem.readInt(u32, data[pos..][0..4], .little);
        const checksum = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
        if (len > max_record) {
            try out.append(allocator, .{ .corrupt = .{ .offset = offset, .remaining = data.len - pos } });
            return .{ .items = try out.toOwnedSlice(allocator), .used = data.len };
        }
        if (len > data.len - pos - 8) {
            try out.append(allocator, .{ .partial = .{ .offset = offset, .have = data.len - pos, .need = 8 + len } });
            return .{ .items = try out.toOwnedSlice(allocator), .used = pos };
        }
        const payload = data[pos + 8 .. pos + 8 + len];
        if (crc.crc32(payload) != checksum) {
            try out.append(allocator, .{ .bad_checksum = .{ .offset = offset, .len = len } });
        } else if (try decodePayload(allocator, payload)) |entry| {
            try out.append(allocator, .{ .record = .{ .offset = offset, .entry = entry } });
        } else {
            try out.append(allocator, .{ .bad_payload = .{ .offset = offset, .len = len } });
        }
        pos += 8 + len;
    }

    if (pos < data.len) {
        try out.append(allocator, .{ .partial = .{ .offset = base + pos, .have = data.len - pos, .need = 8 } });
    }
    return .{ .items = try out.toOwnedSlice(allocator), .used = pos };
}

const DecodeResult = struct {
    entries: []Entry,
    used: usize,
};

fn decode(allocator: std.mem.Allocator, data: []const u8, at_start: bool) !DecodeResult {
    const res = try scan(allocator, data, if (at_start) 0 else 1);
    defer allocator.free(res.items);

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }
    for (res.items) |it| {
        switch (it) {
            .record => |r| try entries.append(allocator, r.entry),
            else => {},
        }
    }
    return .{ .entries = try entries.toOwnedSlice(allocator), .used = res.used };
}

fn decodeText(allocator: std.mem.Allocator, data: []const u8) !DecodeResult {
    const end = std.mem.lastIndexOfScalar(u8, data, '\n') orelse return .{ .entries = try allocator.alloc(Entry, 0), .used = 0 };
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, data[0..end], '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const cmd = try allocator.dupe(u8, line);
        errdefer allocator.free(cmd);
        const cwd = try allocator.dupe(u8, "");
        try entries.append(allocator, .{
            .command = cmd,
            .time = 0,
            .duration_ms = 0,
            .status = 0,
            .session = 0,
            .cwd = cwd,
        });
    }
    return .{ .entries = try entries.toOwnedSlice(allocator), .used = end + 1 };
}

// --- Low-level POSIX helpers ---

fn getEnvSlice(name: [:0]const u8) ?[]const u8 {
    const p = std.c.getenv(name.ptr) orelse return null;
    return std.mem.span(p);
}

fn openFile(allocator: std.mem.Allocator, path: []const u8, flags: posix.O, mode: posix.mode_t) !posix.fd_t {
    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    const fd = std.c.open(z.ptr, flags, mode);
    if (fd < 0) return error.OpenFailed;
    return fd;
}

fn fstatFd(fd: posix.fd_t) ?std.os.linux.Statx {
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .INO = true, .SIZE = true, .TYPE = true, .MODE = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return st;
}

fn fileSize(fd: posix.fd_t) u64 {
    const st = fstatFd(fd) orelse return 0;
    return @intCast(st.size);
}

fn readAllFd(allocator: std.mem.Allocator, fd: posix.fd_t) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(allocator);
}

fn writeAllFd(fd: posix.fd_t, data: []const u8) !void {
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

fn mkdirAll(allocator: std.mem.Allocator, path: []const u8) !void {
    if (path.len == 0) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var i: usize = 0;
    if (path[0] == '/') {
        try buf.append(allocator, '/');
        i = 1;
    }
    while (i <= path.len) {
        if (i == path.len or path[i] == '/') {
            if (buf.items.len > 0) {
                const z = try allocator.dupeSentinel(u8, buf.items, 0);
                defer allocator.free(z);
                _ = std.c.mkdir(z.ptr, 0o755);
            }
            if (i < path.len) try buf.append(allocator, '/');
        } else {
            try buf.append(allocator, path[i]);
        }
        i += 1;
    }
}

fn pathExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(z);
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st);
    return std.os.linux.errno(rc) == .SUCCESS;
}

fn isDirPath(allocator: std.mem.Allocator, path: []const u8) bool {
    const z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(z);
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    return (st.mode & std.c.S.IFMT) == std.c.S.IFDIR;
}

// --- Tests ---

fn testTmpPath(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const dir = try std.fmt.allocPrint(allocator, "/tmp/flesh-zig-hist-{s}-{d}", .{ name, pid });
    defer allocator.free(dir);
    try mkdirAll(allocator, dir);
    const p = try std.fmt.allocPrint(allocator, "{s}/history", .{dir});
    const pz = try allocator.dupeSentinel(u8, p, 0);
    defer allocator.free(pz);
    _ = std.c.unlink(pz.ptr);
    return p;
}

test "round trip and live sharing" {
    const allocator = std.testing.allocator;
    const p = try testTmpPath(allocator, "share");
    defer allocator.free(p);

    var a = try History.open(allocator, p, .binary);
    defer a.deinit();
    var b = try History.open(allocator, p, .binary);
    defer b.deinit();

    try a.add("ls -l", "/tmp", 1, 2, 0, 3);
    try b.add("make", "/src", 1, 2, 2, 3);
    try a.add("ls -l", "/", 1, 2, 0, 3);
    b.sync();
    a.sync();

    try std.testing.expectEqual(@as(usize, 2), a.commandList().len);
    try std.testing.expectEqualStrings("make", a.commandList()[0]);
    try std.testing.expectEqualStrings("ls -l", a.commandList()[1]);
    try std.testing.expectEqual(@as(usize, 2), b.commandList().len);
    try std.testing.expectEqualStrings("make", b.entryList()[1].command);
    try std.testing.expectEqualStrings("/src", b.entryList()[1].cwd);
    try std.testing.expectEqual(@as(i32, 2), b.entryList()[1].status);

    var c = try History.open(allocator, p, .binary);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 3), c.entryList().len);
}

test "torn and corrupt records" {
    const allocator = std.testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    try data.appendSlice(allocator, magic);

    const good = try encode(allocator, .{ .command = @constCast("good"), .cwd = @constCast("/"), .time = 1, .duration_ms = 2, .status = 0, .session = 3 });
    defer allocator.free(good);
    try data.appendSlice(allocator, good);

    const bad = try encode(allocator, .{ .command = @constCast("bad"), .cwd = @constCast("/"), .time = 1, .duration_ms = 2, .status = 0, .session = 3 });
    defer allocator.free(bad);
    bad[bad.len - 1] ^= 0xff;
    try data.appendSlice(allocator, bad);

    const tail = try encode(allocator, .{ .command = @constCast("later"), .cwd = @constCast("/"), .time = 1, .duration_ms = 2, .status = 0, .session = 3 });
    defer allocator.free(tail);
    const full = data.items.len + tail.len;
    try data.appendSlice(allocator, tail[0 .. tail.len - 3]);

    const dec = try decode(allocator, data.items, true);
    defer {
        for (dec.entries) |e| e.deinit(allocator);
        allocator.free(dec.entries);
    }
    try std.testing.expectEqual(@as(usize, 1), dec.entries.len);
    try std.testing.expectEqualStrings("good", dec.entries[0].command);
    try std.testing.expectEqual(full - tail.len, dec.used);

    const scanned = try scan(allocator, data.items, 0);
    defer {
        for (scanned.items) |it| it.deinit(allocator);
        allocator.free(scanned.items);
    }
    try std.testing.expect(scanned.items[1] == .bad_checksum);
    try std.testing.expect(scanned.items[2] == .partial);

    const not_hist = try scan(allocator, "not a history file", 0);
    defer allocator.free(not_hist.items);
    try std.testing.expectEqual(@as(usize, 1), not_hist.items.len);
    try std.testing.expect(not_hist.items[0] == .not_history);
}

test "suggestions prefer context" {
    const allocator = std.testing.allocator;
    const p = try testTmpPath(allocator, "suggest");
    defer allocator.free(p);

    var h = try History.open(allocator, p, .binary);
    defer h.deinit();
    try h.add("git push --force", "/a", 1, 2, 1, 3);
    try h.add("git pull", "/b", 1, 2, 0, 3);
    try h.add("git push", "/a", 1, 2, 0, 3);

    const s1 = (try h.suggest(allocator, "git pu", "/a")).?;
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("git push", s1);

    const s2 = (try h.suggest(allocator, "git pul", "/a")).?;
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("git pull", s2);

    const s3 = (try h.suggest(allocator, "git push", "/a")).?;
    defer allocator.free(s3);
    try std.testing.expectEqualStrings("git push --force", s3);

    try std.testing.expectEqual(@as(?[]u8, null), try h.suggest(allocator, "zzz", "/a"));
}

test "compaction keeps latest" {
    const allocator = std.testing.allocator;
    const p = try testTmpPath(allocator, "compact");
    defer allocator.free(p);

    var h = try History.open(allocator, p, .binary);
    defer h.deinit();
    var i: i32 = 0;
    while (i < 5) : (i += 1) {
        try h.add("same", "/", 1, 2, i, 3);
    }
    try h.add("other", "/", 1, 2, 0, 3);
    try h.compact(true);
    h.sync();
    try std.testing.expectEqual(@as(usize, 2), h.entryList().len);
    try std.testing.expectEqualStrings("same", h.commandList()[0]);
    try std.testing.expectEqualStrings("other", h.commandList()[1]);
}

test "text format" {
    const allocator = std.testing.allocator;
    const p = try testTmpPath(allocator, "text");
    defer allocator.free(p);

    var a = try History.open(allocator, p, .text);
    defer a.deinit();
    try a.add("echo one", "", 0, 0, 0, 0);

    var b = try History.open(allocator, p, .text);
    defer b.deinit();
    try b.add("echo two", "", 0, 0, 0, 0);

    a.sync();
    try std.testing.expectEqual(@as(usize, 2), a.commandList().len);
    try std.testing.expectEqualStrings("echo one", a.commandList()[0]);
    try std.testing.expectEqualStrings("echo two", a.commandList()[1]);
}

test "history expansion" {
    const a = std.testing.allocator;
    var h: History = .{
        .allocator = a,
        .path = try a.dupe(u8, "/nonexistent/flesh-history"),
        .format = .binary,
    };
    defer h.deinit();
    for ([_][]const u8{ "echo one", "ls -l /tmp", "echo two three" }) |c| {
        try h.commands.append(a, try a.dupe(u8, c));
    }

    const Case = struct { in: []const u8, out: []const u8 };
    const cases = [_]Case{
        .{ .in = "!!", .out = "echo two three" },
        .{ .in = "!!\n", .out = "echo two three\n" },
        .{ .in = "!$", .out = "three" },
        .{ .in = "!^", .out = "two" },
        .{ .in = "!*", .out = "two three" },
        .{ .in = "!1", .out = "echo one" },
        .{ .in = "!-2", .out = "ls -l /tmp" },
        .{ .in = "!ls", .out = "ls -l /tmp" },
        .{ .in = "!?mp?", .out = "ls -l /tmp" },
        .{ .in = "echo !! > file", .out = "echo echo two three > file" },
        .{ .in = "echo '!!'", .out = "echo '!!'" },
        .{ .in = "echo \"!!\"", .out = "echo \"echo two three\"" },
        .{ .in = "echo \\!x", .out = "echo \\!x" },
        .{ .in = "echo \\\\!!", .out = "echo \\\\echo two three" },
        .{ .in = "echo ! x", .out = "echo ! x" },
    };
    for (cases) |c| {
        const got = try h.expand(a, c.in);
        switch (got) {
            .expanded => |s| {
                defer a.free(s);
                try std.testing.expectEqualStrings(c.out, s);
            },
            .not_found => return error.TestUnexpectedResult,
        }
    }
    switch (try h.expand(a, "!nosuch")) {
        .expanded => |s| {
            a.free(s);
            return error.TestUnexpectedResult;
        },
        .not_found => |tok| try std.testing.expectEqualStrings("!nosuch", tok),
    }
}
