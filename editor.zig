//! Interactive line editor: emacs & vi modes, multi-line editing, history
//! browsing + Ctrl+R fuzzy search, inline suggestions, interactive Tab menu,
//! bracketed paste, and live syntax highlighting.

const std = @import("std");
const posix = std.posix;
const term = @import("term.zig");
const style_mod = @import("style.zig");

pub const Key = term.Key;
pub const KeyReader = term.KeyReader;
pub const RawMode = term.RawMode;
pub const Role = style_mod.Role;
pub const Theme = style_mod.Theme;

/// One Tab completion choice.
pub const Candidate = struct {
    insert: []u8,
    suffix: []u8,
    display: []u8,
    desc: []u8,

    pub fn deinit(self: *Candidate, allocator: std.mem.Allocator) void {
        allocator.free(self.insert);
        allocator.free(self.suffix);
        allocator.free(self.display);
        allocator.free(self.desc);
    }
};

pub const Completion = struct {
    /// Codepoint index where the replaced text starts; it ends at the cursor.
    start: usize = 0,
    items: std.ArrayList(Candidate) = .empty,

    pub fn deinit(self: *Completion, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| item.deinit(allocator);
        self.items.deinit(allocator);
    }
};

pub const ReadResult = union(enum) {
    line: []u8,
    eof,
    interrupted,
};

pub const IsCompleteFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, text: []const u8) bool,
};

pub const HighlightFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, text: []const u8) anyerror![]Role,
};

pub const SuggestFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, text: []const u8) ?[]const u8,
};

pub const RefreshResult = struct {
    prompt: []u8,
    right: []u8,
};

pub const RefreshFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) ?RefreshResult,
};

pub const CompleteFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, text: []const u8, cursor: usize) ?Completion,
};

pub const Request = struct {
    prompt: []const u8,
    continuation: []const u8,
    is_complete: IsCompleteFn,
    highlight: ?HighlightFn = null,
    theme: *const Theme,
    history: []const []const u8 = &.{},
    suggest: ?SuggestFn = null,
    right_prompt: []const u8 = "",
    transient: ?[]const u8 = null,
    wake_fd: posix.fd_t = -1,
    refresh: ?RefreshFn = null,
    complete: ?CompleteFn = null,
    vi: bool = false,
};

const Search = struct {
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList([]u8) = .empty,
    selected: usize = 0,
    original: std.ArrayList(u21) = .empty,
    orig_cursor: usize = 0,

    fn deinit(self: *Search, allocator: std.mem.Allocator) void {
        self.query.deinit(allocator);
        for (self.matches.items) |m| allocator.free(m);
        self.matches.deinit(allocator);
        self.original.deinit(allocator);
    }

    fn setMatches(self: *Search, allocator: std.mem.Allocator, next: std.ArrayList([]u8)) void {
        for (self.matches.items) |m| allocator.free(m);
        self.matches.deinit(allocator);
        self.matches = next;
        self.selected = 0;
    }
};

const Menu = struct {
    start: usize = 0,
    orig_buf: std.ArrayList(u21) = .empty,
    orig_cursor: usize = 0,
    items: std.ArrayList(Candidate) = .empty,
    selected: usize = 0,
    cols: usize = 1,
    rows: usize = 1,

    fn deinit(self: *Menu, allocator: std.mem.Allocator) void {
        self.orig_buf.deinit(allocator);
        for (self.items.items) |*item| item.deinit(allocator);
        self.items.deinit(allocator);
    }
};

const UndoEntry = struct {
    buf: []u21,
    cursor: usize,
};

const Vi = struct {
    normal: bool = false,
    pending: ?u21 = null,
    count: ?usize = null,
    undo: std.ArrayList(UndoEntry) = .empty,

    fn deinit(self: *Vi, allocator: std.mem.Allocator) void {
        for (self.undo.items) |e| allocator.free(e.buf);
        self.undo.deinit(allocator);
    }
};

const ViAction = union(enum) {
    handled,
    pass: Key,
};

const State = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u21) = .empty,
    cursor: usize = 0,
    cursor_row: usize = 0,
    head_rows: usize = 0,
    end_row: usize = 0,
    menu: ?Menu = null,
    prompt: []u8,
    right: []u8,
    history_pos: usize = 0,
    edited: std.ArrayList(u21) = .empty,
    prefix: []u8,
    suggestion: []u8,
    search: ?Search = null,
    vi: Vi = .{},

    fn init(allocator: std.mem.Allocator, prompt: []const u8, right: []const u8, history_len: usize) !State {
        return .{
            .allocator = allocator,
            .prompt = try allocator.dupe(u8, prompt),
            .right = try allocator.dupe(u8, right),
            .history_pos = history_len,
            .prefix = try allocator.dupe(u8, ""),
            .suggestion = try allocator.dupe(u8, ""),
        };
    }

    fn deinit(self: *State) void {
        const a = self.allocator;
        self.buf.deinit(a);
        if (self.menu) |*m| m.deinit(a);
        a.free(self.prompt);
        a.free(self.right);
        self.edited.deinit(a);
        a.free(self.prefix);
        a.free(self.suggestion);
        if (self.search) |*s| s.deinit(a);
        self.vi.deinit(a);
    }

    fn clearMenu(self: *State) void {
        if (self.menu) |*m| {
            m.deinit(self.allocator);
            self.menu = null;
        }
    }

    fn clearSearch(self: *State) void {
        if (self.search) |*s| {
            s.deinit(self.allocator);
            self.search = null;
        }
    }

    fn setBufFromUtf8(self: *State, text: []const u8) !void {
        self.buf.clearRetainingCapacity();
        try appendUtf8Codepoints(self.allocator, &self.buf, text);
        self.cursor = self.buf.items.len;
    }

    fn setBufFromSlice(self: *State, src: []const u21, cursor: usize) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.allocator, src);
        self.cursor = @min(cursor, self.buf.items.len);
    }

    fn toUtf8(self: *const State) ![]u8 {
        return codepointsToUtf8(self.allocator, self.buf.items);
    }
};

pub const Editor = struct {
    allocator: std.mem.Allocator,
    input: posix.fd_t,
    output: posix.fd_t,
    kill: []u8,

    pub fn init(allocator: std.mem.Allocator, input: posix.fd_t, output: posix.fd_t) Editor {
        return .{
            .allocator = allocator,
            .input = input,
            .output = output,
            .kill = &.{},
        };
    }

    pub fn deinit(self: *Editor) void {
        if (self.kill.len > 0) self.allocator.free(self.kill);
        self.kill = &.{};
    }

    fn setKill(self: *Editor, slice: []const u21) !void {
        const s = try codepointsToUtf8(self.allocator, slice);
        if (self.kill.len > 0) self.allocator.free(self.kill);
        self.kill = s;
    }

    pub fn read(self: *Editor, req: *const Request) !ReadResult {
        const raw = try RawMode.enable(self.input);
        defer raw.deinit();

        term.writeAll(self.output, "\x1b[?2004h") catch {};
        defer term.writeAll(self.output, if (req.vi) "\x1b[?2004l\x1b[0 q" else "\x1b[?2004l") catch {};

        var st = try State.init(self.allocator, req.prompt, req.right_prompt, req.history.len);
        defer st.deinit();

        if (req.vi) {
            term.writeAll(self.output, "\x1b[6 q") catch {};
        }

        var keys = KeyReader.init(self.allocator, self.input);
        defer keys.deinit();

        self.render(&st, req);
        while (true) {
            const wake_ready: bool = keys.waitOther(req.wake_fd) catch |err| switch (err) {
                error.Interrupted => {
                    self.render(&st, req);
                    continue;
                },
                else => false,
            };
            if (wake_ready) {
                if (req.refresh) |rf| {
                    if (rf.call(rf.ctx, self.allocator)) |res| {
                        self.allocator.free(st.prompt);
                        self.allocator.free(st.right);
                        st.prompt = res.prompt;
                        st.right = res.right;
                    }
                }
                self.render(&st, req);
                continue;
            }

            const key = keys.readKey() catch |err| switch (err) {
                error.Interrupted => {
                    self.render(&st, req);
                    continue;
                },
                else => return .eof,
            };
            defer key.deinit(self.allocator);

            if (try self.handle(&st, key, req)) |res| {
                return res;
            }
            self.render(&st, req);
        }
    }

    fn handle(self: *Editor, st: *State, raw_key: Key, req: *const Request) !?ReadResult {
        const after_search = (try self.handleSearch(st, raw_key, req)) orelse return null;
        const after_menu = (try self.handleMenu(st, after_search, req)) orelse return null;

        var key: Key = after_menu;
        if (req.vi and !st.vi.normal) {
            switch (key) {
                .alt => |ch| {
                    st.vi.normal = true;
                    st.cursor -|= 1;
                    term.writeAll(self.output, "\x1b[2 q") catch {};
                    key = .{ .char = ch };
                },
                .esc => {
                    st.vi.normal = true;
                    st.cursor -|= 1;
                    term.writeAll(self.output, "\x1b[2 q") catch {};
                    return null;
                },
                else => {},
            }
        }
        if (req.vi and st.vi.normal) {
            switch (try self.viNormal(st, key, req)) {
                .handled => return null,
                .pass => |k| key = k,
            }
        }

        const at_end = st.cursor == st.buf.items.len;
        if (at_end and st.suggestion.len > 0) {
            switch (key) {
                .right, .end => {
                    const s = st.suggestion;
                    st.suggestion = try self.allocator.dupe(u8, "");
                    defer self.allocator.free(s);
                    try self.insertUtf8(st, s);
                    return null;
                },
                .ctrl => |c| if (c == 'f' or c == 'e') {
                    const s = st.suggestion;
                    st.suggestion = try self.allocator.dupe(u8, "");
                    defer self.allocator.free(s);
                    try self.insertUtf8(st, s);
                    return null;
                },
                .ctrl_right => {
                    try self.acceptSuggestionWord(st);
                    return null;
                },
                .alt => |c| if (c == 'f') {
                    try self.acceptSuggestionWord(st);
                    return null;
                },
                else => {},
            }
        }

        const is_hist_nav = switch (key) {
            .up, .down => true,
            .ctrl => |c| c == 'p' or c == 'n',
            else => false,
        };
        if (!is_hist_nav) {
            st.history_pos = req.history.len;
        }

        switch (key) {
            .enter => {
                const line = try st.toUtf8();
                if (req.is_complete.call(req.is_complete.ctx, line)) {
                    self.finish(st, req, "\n", true);
                    return .{ .line = line };
                }
                self.allocator.free(line);
                try self.insertUtf8(st, "\n");
            },
            .alt_enter => try self.insertUtf8(st, "\n"),
            .ctrl => |c| switch (c) {
                'c' => {
                    self.finish(st, req, "^C\n", false);
                    return .interrupted;
                },
                'd' => {
                    if (st.buf.items.len == 0) {
                        self.finish(st, req, "\n", true);
                        return .eof;
                    }
                    if (st.cursor < st.buf.items.len) {
                        _ = st.buf.orderedRemove(st.cursor);
                    }
                },
                'h' => {
                    if (st.cursor > 0) {
                        st.cursor -= 1;
                        _ = st.buf.orderedRemove(st.cursor);
                    }
                },
                'b' => st.cursor -|= 1,
                'f' => st.cursor = @min(st.cursor + 1, st.buf.items.len),
                'a' => st.cursor = lineStart(st.buf.items, st.cursor),
                'e' => st.cursor = lineEnd(st.buf.items, st.cursor),
                'k' => {
                    var end = lineEnd(st.buf.items, st.cursor);
                    if (end == st.cursor and end < st.buf.items.len) end += 1;
                    try self.setKill(st.buf.items[st.cursor..end]);
                    removeRange(&st.buf, st.cursor, end);
                },
                'u' => {
                    const start = lineStart(st.buf.items, st.cursor);
                    try self.setKill(st.buf.items[start..st.cursor]);
                    removeRange(&st.buf, start, st.cursor);
                    st.cursor = start;
                },
                'w' => {
                    const start = wordLeft(st.buf.items, st.cursor, isNonSpace);
                    try self.setKill(st.buf.items[start..st.cursor]);
                    removeRange(&st.buf, start, st.cursor);
                    st.cursor = start;
                },
                'y' => {
                    if (self.kill.len > 0) {
                        const k = try self.allocator.dupe(u8, self.kill);
                        defer self.allocator.free(k);
                        try self.insertUtf8(st, k);
                    }
                },
                't' => {
                    if (st.cursor > 0 and st.buf.items.len >= 2) {
                        const i = if (st.cursor == st.buf.items.len) st.cursor - 1 else st.cursor;
                        std.mem.swap(u21, &st.buf.items[i - 1], &st.buf.items[i]);
                        st.cursor = i + 1;
                    }
                },
                'p' => {
                    if (!moveLine(st, -1)) {
                        try historyStep(st, req.history, -1, true);
                    }
                },
                'n' => {
                    if (!moveLine(st, 1)) {
                        try historyStep(st, req.history, 1, true);
                    }
                },
                'r' => {
                    var matches = try searchHistory(self.allocator, req.history, "");
                    errdefer {
                        for (matches.items) |m| self.allocator.free(m);
                        matches.deinit(self.allocator);
                    }
                    var orig: std.ArrayList(u21) = .empty;
                    errdefer orig.deinit(self.allocator);
                    try orig.appendSlice(self.allocator, st.buf.items);
                    const orig_cursor = st.cursor;
                    if (matches.items.len > 0) {
                        try st.setBufFromUtf8(matches.items[0]);
                    }
                    st.clearSearch();
                    st.search = .{
                        .matches = matches,
                        .selected = 0,
                        .original = orig,
                        .orig_cursor = orig_cursor,
                    };
                },
                'l' => {
                    term.writeAll(self.output, "\x1b[H\x1b[2J") catch {};
                    st.cursor_row = 0;
                    st.head_rows = 0;
                },
                else => {},
            },
            .char => |c| {
                try st.buf.insert(self.allocator, st.cursor, c);
                st.cursor += 1;
            },
            .paste => |s| try self.insertUtf8(st, s),
            .tab => {
                try self.tab(st, req);
                return null;
            },
            .backspace => {
                if (st.cursor > 0) {
                    st.cursor -= 1;
                    _ = st.buf.orderedRemove(st.cursor);
                }
            },
            .delete => {
                if (st.cursor < st.buf.items.len) {
                    _ = st.buf.orderedRemove(st.cursor);
                }
            },
            .left => st.cursor -|= 1,
            .right => st.cursor = @min(st.cursor + 1, st.buf.items.len),
            .home => st.cursor = lineStart(st.buf.items, st.cursor),
            .end => st.cursor = lineEnd(st.buf.items, st.cursor),
            .ctrl_left => st.cursor = wordLeft(st.buf.items, st.cursor, isWord),
            .ctrl_right => st.cursor = wordRight(st.buf.items, st.cursor, isWord),
            .alt_backspace, .ctrl_backspace => {
                const start = wordLeft(st.buf.items, st.cursor, isWord);
                try self.setKill(st.buf.items[start..st.cursor]);
                removeRange(&st.buf, start, st.cursor);
                st.cursor = start;
            },
            .alt => |c| switch (c) {
                'b' => st.cursor = wordLeft(st.buf.items, st.cursor, isWord),
                'f' => st.cursor = wordRight(st.buf.items, st.cursor, isWord),
                'd' => {
                    const end = wordRight(st.buf.items, st.cursor, isWord);
                    try self.setKill(st.buf.items[st.cursor..end]);
                    removeRange(&st.buf, st.cursor, end);
                },
                else => {},
            },
            .up => {
                if (!moveLine(st, -1)) {
                    try historyStep(st, req.history, -1, true);
                }
            },
            .down => {
                if (!moveLine(st, 1)) {
                    try historyStep(st, req.history, 1, true);
                }
            },
            else => {},
        }
        return null;
    }

    fn acceptSuggestionWord(self: *Editor, st: *State) !void {
        var sug: std.ArrayList(u21) = .empty;
        defer sug.deinit(self.allocator);
        try appendUtf8Codepoints(self.allocator, &sug, st.suggestion);
        const n = wordRight(sug.items, 0, isWord);
        for (sug.items[0..n]) |cp| {
            try st.buf.insert(self.allocator, st.cursor, cp);
            st.cursor += 1;
        }
    }

    fn insertUtf8(self: *Editor, st: *State, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) {
            const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(i + step, s.len);
            const cp: u21 = if (end - i == step)
                (std.unicode.utf8Decode(s[i..end]) catch 0xfffd)
            else
                0xfffd;
            try st.buf.insert(self.allocator, st.cursor, cp);
            st.cursor += 1;
            i = end;
        }
    }

    fn viInsertMode(self: *Editor, st: *State) void {
        st.vi.normal = false;
        term.writeAll(self.output, "\x1b[6 q") catch {};
    }

    fn viSnapshot(st: *State) !void {
        const copy = try st.allocator.dupe(u21, st.buf.items);
        errdefer st.allocator.free(copy);
        try st.vi.undo.append(st.allocator, .{ .buf = copy, .cursor = st.cursor });
    }

    fn viClamp(st: *State) void {
        if (st.vi.normal and st.buf.items.len > 0 and st.cursor >= st.buf.items.len) {
            st.cursor = st.buf.items.len - 1;
        }
    }

    fn viMotion(buf: []const u21, cur: usize, key: Key, count: usize) ?usize {
        const n = buf.len;
        var p = cur;
        var iter: usize = 0;
        while (iter < count) : (iter += 1) {
            p = switch (key) {
                .left, .backspace, .ctrl_backspace => p -| 1,
                .right => @min(p + 1, n),
                .home => lineStart(buf, p),
                .end => lineEnd(buf, p),
                .char => |ch| switch (ch) {
                    'h' => p -| 1,
                    'l', ' ' => @min(p + 1, n),
                    '0' => lineStart(buf, p),
                    '^' => blk: {
                        const s = lineStart(buf, p);
                        const e = lineEnd(buf, p);
                        var k = s;
                        while (k < e and isWhitespace(buf[k])) : (k += 1) {}
                        break :blk k;
                    },
                    '$' => lineEnd(buf, p),
                    'w' => viNextWord(buf, p, false),
                    'W' => viNextWord(buf, p, true),
                    'b' => viPrevWord(buf, p, false),
                    'B' => viPrevWord(buf, p, true),
                    'e' => viWordEnd(buf, p, false),
                    'E' => viWordEnd(buf, p, true),
                    else => return null,
                },
                else => return null,
            };
        }
        return p;
    }

    fn viNormal(self: *Editor, st: *State, key: Key, req: *const Request) !ViAction {
        switch (key) {
            .enter, .ctrl, .tab, .paste, .up, .down => {
                st.vi.pending = null;
                st.vi.count = null;
                return .{ .pass = key };
            },
            else => {},
        }
        if (key == .char and key.char >= '0' and key.char <= '9') {
            if (key.char != '0' or st.vi.count != null) {
                const digit: usize = @intCast(key.char - '0');
                const c = (st.vi.count orelse 0) * 10 + digit;
                st.vi.count = @min(c, 10_000);
                return .handled;
            }
        }
        const count = st.vi.count orelse 1;
        st.vi.count = null;
        const n = st.buf.items.len;

        if (st.vi.pending) |op| {
            st.vi.pending = null;
            if (op == 'r') {
                if (key == .char and st.cursor + count <= n) {
                    try viSnapshot(st);
                    for (st.cursor..st.cursor + count) |idx| {
                        st.buf.items[idx] = key.char;
                    }
                    st.cursor += count - 1;
                }
                return .handled;
            }
            var a: usize = 0;
            var b: usize = 0;
            if (key == .char and key.char == op) {
                a = lineStart(st.buf.items, st.cursor);
                b = lineEnd(st.buf.items, st.cursor);
            } else {
                var eff_key = key;
                if (op == 'c' and key == .char) {
                    if (key.char == 'w') eff_key = .{ .char = 'e' };
                    if (key.char == 'W') eff_key = .{ .char = 'E' };
                }
                const t = viMotion(st.buf.items, st.cursor, eff_key, count) orelse return .handled;
                const inclusive = eff_key == .char and (eff_key.char == 'e' or eff_key.char == 'E');
                if (t >= st.cursor) {
                    a = st.cursor;
                    b = if (inclusive) @min(t + 1, n) else t;
                } else {
                    a = t;
                    b = st.cursor;
                }
            }
            try self.setKill(st.buf.items[a..b]);
            if (op != 'y') {
                try viSnapshot(st);
                removeRange(&st.buf, a, b);
            }
            st.cursor = a;
            if (op == 'c') {
                self.viInsertMode(st);
                return .handled;
            }
            viClamp(st);
            return .handled;
        }

        if (viMotion(st.buf.items, st.cursor, key, count)) |t| {
            st.cursor = t;
            viClamp(st);
            return .handled;
        }

        switch (key) {
            .insert => {
                try viSnapshot(st);
                self.viInsertMode(st);
            },
            .delete => {
                if (st.cursor < n) {
                    try viSnapshot(st);
                    const end = @min(st.cursor + count, lineEnd(st.buf.items, st.cursor));
                    try self.setKill(st.buf.items[st.cursor..end]);
                    removeRange(&st.buf, st.cursor, end);
                    viClamp(st);
                }
            },
            .char => |ch| switch (ch) {
                'i' => {
                    try viSnapshot(st);
                    self.viInsertMode(st);
                },
                'a' => {
                    try viSnapshot(st);
                    st.cursor = @min(st.cursor + 1, n);
                    self.viInsertMode(st);
                },
                'I' => {
                    try viSnapshot(st);
                    st.cursor = viMotion(st.buf.items, st.cursor, .{ .char = '^' }, 1) orelse 0;
                    self.viInsertMode(st);
                },
                'A' => {
                    try viSnapshot(st);
                    st.cursor = lineEnd(st.buf.items, st.cursor);
                    self.viInsertMode(st);
                },
                'x' => {
                    if (st.cursor < n) {
                        try viSnapshot(st);
                        const end = @min(st.cursor + count, lineEnd(st.buf.items, st.cursor));
                        try self.setKill(st.buf.items[st.cursor..end]);
                        removeRange(&st.buf, st.cursor, end);
                        viClamp(st);
                    }
                },
                'X' => {
                    const start = @max(st.cursor -| count, lineStart(st.buf.items, st.cursor));
                    if (start < st.cursor) {
                        try viSnapshot(st);
                        try self.setKill(st.buf.items[start..st.cursor]);
                        removeRange(&st.buf, start, st.cursor);
                        st.cursor = start;
                    }
                },
                'D', 'C' => {
                    try viSnapshot(st);
                    const end = lineEnd(st.buf.items, st.cursor);
                    try self.setKill(st.buf.items[st.cursor..end]);
                    removeRange(&st.buf, st.cursor, end);
                    if (ch == 'C') {
                        self.viInsertMode(st);
                    } else {
                        viClamp(st);
                    }
                },
                's' => {
                    try viSnapshot(st);
                    const end = @min(st.cursor + count, lineEnd(st.buf.items, st.cursor));
                    try self.setKill(st.buf.items[st.cursor..end]);
                    removeRange(&st.buf, st.cursor, end);
                    self.viInsertMode(st);
                },
                'S' => {
                    try viSnapshot(st);
                    const s = lineStart(st.buf.items, st.cursor);
                    const e = lineEnd(st.buf.items, st.cursor);
                    try self.setKill(st.buf.items[s..e]);
                    removeRange(&st.buf, s, e);
                    st.cursor = s;
                    self.viInsertMode(st);
                },
                'd', 'c', 'y', 'r' => {
                    st.vi.pending = ch;
                    st.vi.count = if (count > 1) count else null;
                },
                'p', 'P' => {
                    if (self.kill.len > 0) {
                        try viSnapshot(st);
                        const at = if (ch == 'p' and n > 0) @min(st.cursor + 1, n) else st.cursor;
                        var k_cps: std.ArrayList(u21) = .empty;
                        defer k_cps.deinit(self.allocator);
                        try appendUtf8Codepoints(self.allocator, &k_cps, self.kill);
                        if (k_cps.items.len > 0) {
                            var pos = at;
                            var rep: usize = 0;
                            while (rep < count) : (rep += 1) {
                                for (k_cps.items) |cp| {
                                    try st.buf.insert(self.allocator, pos, cp);
                                    pos += 1;
                                }
                            }
                            st.cursor = pos - 1;
                        }
                    }
                },
                '~' => {
                    if (st.cursor < n) {
                        try viSnapshot(st);
                        const end = @min(st.cursor + count, n);
                        for (st.cursor..end) |idx| {
                            const cp = st.buf.items[idx];
                            if (cp < 128) {
                                const b: u8 = @intCast(cp);
                                st.buf.items[idx] = if (std.ascii.isUpper(b)) std.ascii.toLower(b) else std.ascii.toUpper(b);
                            }
                        }
                        st.cursor = end;
                        viClamp(st);
                    }
                },
                'u' => {
                    if (st.vi.undo.items.len > 0) {
                        const entry = st.vi.undo.pop().?;
                        defer self.allocator.free(entry.buf);
                        try st.setBufFromSlice(entry.buf, entry.cursor);
                        viClamp(st);
                    }
                },
                'k' => {
                    try historyStep(st, req.history, -1, false);
                    st.cursor = 0;
                },
                'j' => {
                    try historyStep(st, req.history, 1, false);
                    st.cursor = 0;
                },
                else => {},
            },
            else => {},
        }
        return .handled;
    }

    fn handleSearch(self: *Editor, st: *State, key: Key, req: *const Request) !?Key {
        if (st.search == null) return key;
        var s = &st.search.?;
        var requery = false;
        switch (key) {
            .char => |cp| {
                var enc: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &enc) catch 0;
                try s.query.appendSlice(self.allocator, enc[0..len]);
                requery = true;
            },
            .paste => |p| {
                for (p) |b| {
                    if (b != '\n' and b != '\r') try s.query.append(self.allocator, b);
                }
                requery = true;
            },
            .backspace => {
                popUtf8Char(&s.query);
                requery = true;
            },
            .ctrl_backspace => {
                popUtf8Word(&s.query);
                requery = true;
            },
            .ctrl => |c| switch (c) {
                'h' => {
                    popUtf8Char(&s.query);
                    requery = true;
                },
                'u' => {
                    s.query.clearRetainingCapacity();
                    requery = true;
                },
                'r', 'n' => {
                    if (s.matches.items.len > 0) {
                        s.selected = (s.selected + 1) % s.matches.items.len;
                    }
                },
                'p' => {
                    if (s.matches.items.len > 0) {
                        s.selected = (s.selected + s.matches.items.len - 1) % s.matches.items.len;
                    }
                },
                'c', 'g' => {
                    try st.setBufFromSlice(s.original.items, s.orig_cursor);
                    st.clearSearch();
                    return null;
                },
                else => {
                    if (s.selected < s.matches.items.len) {
                        try st.setBufFromUtf8(s.matches.items[s.selected]);
                    }
                    st.clearSearch();
                    return key;
                },
            },
            .down => {
                if (s.matches.items.len > 0) {
                    s.selected = (s.selected + 1) % s.matches.items.len;
                }
            },
            .up => {
                if (s.matches.items.len > 0) {
                    s.selected = (s.selected + s.matches.items.len - 1) % s.matches.items.len;
                }
            },
            .esc => {
                try st.setBufFromSlice(s.original.items, s.orig_cursor);
                st.clearSearch();
                return null;
            },
            .tab, .right, .left, .home, .end => {
                if (s.selected < s.matches.items.len) {
                    try st.setBufFromUtf8(s.matches.items[s.selected]);
                } else {
                    try st.setBufFromSlice(s.original.items, s.orig_cursor);
                }
                st.clearSearch();
                return null;
            },
            .enter => {
                if (s.selected < s.matches.items.len) {
                    try st.setBufFromUtf8(s.matches.items[s.selected]);
                    st.clearSearch();
                    return .enter;
                }
                try st.setBufFromSlice(s.original.items, s.orig_cursor);
                st.clearSearch();
                return null;
            },
            else => {
                if (s.selected < s.matches.items.len) {
                    try st.setBufFromUtf8(s.matches.items[s.selected]);
                }
                st.clearSearch();
                return key;
            },
        }
        if (requery) {
            const next = try searchHistory(self.allocator, req.history, s.query.items);
            s.setMatches(self.allocator, next);
        }
        if (s.selected < s.matches.items.len) {
            try st.setBufFromUtf8(s.matches.items[s.selected]);
        } else {
            try st.setBufFromSlice(s.original.items, s.orig_cursor);
        }
        return null;
    }

    fn handleMenu(self: *Editor, st: *State, key: Key, req: *const Request) !?Key {
        if (st.menu == null) return key;
        var menu = &st.menu.?;
        const len = menu.items.items.len;
        if (len == 0) {
            st.clearMenu();
            return key;
        }
        const rows = @max(menu.rows, 1);
        switch (key) {
            .tab, .down => {
                menu.selected = (menu.selected + 1) % len;
                try applyMenuSelection(st);
                return null;
            },
            .back_tab, .up => {
                menu.selected = (menu.selected + len - 1) % len;
                try applyMenuSelection(st);
                return null;
            },
            .right => {
                if (menu.cols > 1) {
                    const next = menu.selected + rows;
                    menu.selected = if (next < len) next else (menu.selected + 1) % @min(rows, len);
                } else {
                    menu.selected = (menu.selected + 1) % len;
                }
                try applyMenuSelection(st);
                return null;
            },
            .left => {
                if (menu.cols > 1) {
                    if (menu.selected >= rows) {
                        menu.selected -= rows;
                    } else {
                        const r = menu.selected;
                        const last_col = (len - 1) / rows;
                        const target = last_col * rows + r;
                        menu.selected = if (target < len) target else target -| rows;
                    }
                } else {
                    menu.selected = (menu.selected + len - 1) % len;
                }
                try applyMenuSelection(st);
                return null;
            },
            .ctrl => |c| switch (c) {
                'n' => {
                    menu.selected = (menu.selected + 1) % len;
                    try applyMenuSelection(st);
                    return null;
                },
                'p' => {
                    menu.selected = (menu.selected + len - 1) % len;
                    try applyMenuSelection(st);
                    return null;
                },
                'f' => {
                    if (menu.cols > 1) {
                        const next = menu.selected + rows;
                        menu.selected = if (next < len) next else (menu.selected + 1) % @min(rows, len);
                    } else {
                        menu.selected = (menu.selected + 1) % len;
                    }
                    try applyMenuSelection(st);
                    return null;
                },
                'b' => {
                    if (menu.cols > 1) {
                        if (menu.selected >= rows) {
                            menu.selected -= rows;
                        } else {
                            const r = menu.selected;
                            const last_col = (len - 1) / rows;
                            const target = last_col * rows + r;
                            menu.selected = if (target < len) target else target -| rows;
                        }
                    } else {
                        menu.selected = (menu.selected + len - 1) % len;
                    }
                    try applyMenuSelection(st);
                    return null;
                },
                'g' => {
                    try st.setBufFromSlice(menu.orig_buf.items, menu.orig_cursor);
                    st.clearMenu();
                    return null;
                },
                else => {
                    st.clearMenu();
                    return key;
                },
            },
            .char => |c| {
                if (c == '/' and menu.selected < len) {
                    const sel = &menu.items.items[menu.selected];
                    if (std.mem.eql(u8, sel.suffix, "/") or std.mem.endsWith(u8, sel.insert, "/")) {
                        st.clearMenu();
                        try self.tab(st, req);
                        return null;
                    }
                }
                st.clearMenu();
                return key;
            },
            .enter => {
                st.clearMenu();
                return null;
            },
            .esc => {
                try st.setBufFromSlice(menu.orig_buf.items, menu.orig_cursor);
                st.clearMenu();
                return null;
            },
            else => {
                st.clearMenu();
                return key;
            },
        }
    }

    fn tab(self: *Editor, st: *State, req: *const Request) !void {
        const cf = req.complete orelse return;
        const text = try st.toUtf8();
        defer self.allocator.free(text);
        var comp = cf.call(cf.ctx, self.allocator, text, st.cursor) orelse return;
        var comp_owned = true;
        defer if (comp_owned) comp.deinit(self.allocator);

        if (comp.items.items.len == 0 or comp.start > st.cursor) {
            term.writeAll(self.output, "\x07") catch {};
            return;
        }
        const typed = try codepointsToUtf8(self.allocator, st.buf.items[comp.start..st.cursor]);
        defer self.allocator.free(typed);

        if (comp.items.items.len == 1) {
            const only = &comp.items.items[0];
            const repl = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ only.insert, only.suffix });
            defer self.allocator.free(repl);
            removeRange(&st.buf, comp.start, st.cursor);
            st.cursor = comp.start;
            try self.insertUtf8(st, repl);
            return;
        }

        const common = try commonPrefix(self.allocator, comp.items.items);
        defer self.allocator.free(common);
        if (common.len > typed.len and std.mem.startsWith(u8, common, typed)) {
            removeRange(&st.buf, comp.start, st.cursor);
            st.cursor = comp.start;
            try self.insertUtf8(st, common);
            return;
        }

        var orig: std.ArrayList(u21) = .empty;
        errdefer orig.deinit(self.allocator);
        try orig.appendSlice(self.allocator, st.buf.items);
        const items = comp.items;
        comp_owned = false;

        st.clearMenu();
        st.menu = .{
            .start = comp.start,
            .orig_buf = orig,
            .orig_cursor = st.cursor,
            .items = items,
            .selected = 0,
            .cols = 1,
            .rows = 1,
        };
        try applyMenuSelection(st);
    }

    fn finish(self: *Editor, st: *State, req: *const Request, after: []const u8, accepted: bool) void {
        st.cursor = st.buf.items.len;
        st.clearSearch();
        st.clearMenu();
        if (accepted) {
            if (req.transient) |t| {
                if (self.allocator.dupe(u8, t)) |dup| {
                    self.allocator.free(st.prompt);
                    st.prompt = dup;
                } else |_| {}
                if (self.allocator.dupe(u8, "")) |empty| {
                    self.allocator.free(st.right);
                    st.right = empty;
                } else |_| {}
            }
        }
        var quiet = req.*;
        quiet.suggest = null;
        self.render(st, &quiet);
        term.writeAll(self.output, after) catch {};
    }

    fn render(self: *Editor, st: *State, req: *const Request) void {
        self.renderInner(st, req) catch {};
    }

    fn renderInner(self: *Editor, st: *State, req: *const Request) !void {
        const a = self.allocator;
        const full_prompt = st.prompt;
        var head: []const u8 = "";
        var base_prompt: []const u8 = full_prompt;
        if (std.mem.lastIndexOfScalar(u8, full_prompt, '\n')) |nl| {
            head = full_prompt[0 .. nl + 1];
            base_prompt = full_prompt[nl + 1 ..];
        }

        var search_prompt_owned: ?[]u8 = null;
        defer if (search_prompt_owned) |sp| a.free(sp);
        const prompt_str: []const u8 = if (st.search) |*s| blk: {
            const label = if (s.matches.items.len > 0 or s.query.items.len == 0) "search" else "no match";
            search_prompt_owned = try std.fmt.allocPrint(a, "({s}) `{s}`: ", .{ label, s.query.items });
            break :blk search_prompt_owned.?;
        } else base_prompt;

        const width = @max(term.columns(self.output), 2);
        const pw = term.strWidth(prompt_str);
        const cw = term.strWidth(req.continuation);

        const text = try st.toUtf8();
        defer a.free(text);

        // Update suggestion.
        a.free(st.suggestion);
        st.suggestion = try a.dupe(u8, "");
        if (req.suggest) |sf| {
            if (st.search == null and st.menu == null and st.cursor == st.buf.items.len and
                std.mem.trim(u8, text, " \t").len > 0 and std.mem.indexOfScalar(u8, text, '\n') == null)
            {
                if (sf.call(sf.ctx, text)) |full| {
                    if (std.mem.startsWith(u8, full, text)) {
                        a.free(st.suggestion);
                        st.suggestion = try a.dupe(u8, full[text.len..]);
                    }
                }
            }
        }

        var roles_owned: ?[]Role = null;
        defer if (roles_owned) |r| a.free(r);
        if (req.highlight) |hf| {
            if (st.buf.items.len > 0) {
                roles_owned = hf.call(hf.ctx, a, text) catch null;
            }
        }
        const roles: []const Role = roles_owned orelse &.{};

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);

        const up = st.cursor_row + st.head_rows;
        if (up > 0) try appendFmt(a, &out, "\x1b[{d}A", .{up});
        try out.appendSlice(a, "\r\x1b[J");

        // Write prompt head (lines above the last prompt line).
        for (head) |b| {
            if (b == '\n') {
                try out.appendSlice(a, "\r\n");
            } else {
                try out.append(a, b);
            }
        }
        var head_rows: usize = 0;
        if (head.len > 0) {
            var line_start: usize = 0;
            for (head, 0..) |b, idx| {
                if (b == '\n') {
                    const w = term.strWidth(head[line_start..idx]);
                    head_rows += if (w == 0) 1 else 1 + (w - 1) / width;
                    line_start = idx + 1;
                }
            }
        }
        st.head_rows = head_rows;
        try out.appendSlice(a, prompt_str);

        const rw = term.strWidth(st.right);
        var first_line_w: usize = 0;
        for (st.buf.items) |cp| {
            if (cp == '\n') break;
            first_line_w += term.charWidth(cp);
        }
        first_line_w += term.strWidth(st.suggestion);
        if (rw > 0 and st.search == null and pw + first_line_w + rw + 2 <= width) {
            try appendFmt(a, &out, "\r\x1b[{d}C{s}\x1b[0m\r", .{ width - rw, st.right });
            if (pw > 0) try appendFmt(a, &out, "\x1b[{d}C", .{pw});
        }

        var row: usize = pw / width;
        var col: usize = pw % width;
        var wrapped = pw > 0 and col == 0;
        var crow: usize = row;
        var ccol: usize = col;
        var current: Role = .normal;

        for (st.buf.items, 0..) |cp, i| {
            if (i == st.cursor) {
                crow = row;
                ccol = col;
            }
            const role: Role = if (i < roles.len) roles[i] else .normal;
            if (role != current) {
                try out.appendSlice(a, "\x1b[0m");
                try out.appendSlice(a, req.theme.get(role));
                current = role;
            }
            if (cp == '\n') {
                try out.appendSlice(a, "\x1b[0m\n");
                try out.appendSlice(a, req.continuation);
                try out.appendSlice(a, req.theme.get(current));
                if (!wrapped) row += 1;
                col = cw % width;
                row += cw / width;
                wrapped = false;
                continue;
            }
            const w = term.charWidth(cp);
            if (col + w > width) {
                row += 1;
                col = 0;
            }
            if (cp < 0x20 or cp == 0x7f) {
                try out.append(a, '^');
                try out.append(a, if (cp == 0x7f) '?' else @as(u8, @intCast(cp)) + '@');
            } else {
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch 0;
                try out.appendSlice(a, enc[0..elen]);
            }
            col += w;
            wrapped = false;
            if (col >= width) {
                row += 1;
                col = 0;
                wrapped = true;
            }
        }
        if (st.cursor >= st.buf.items.len) {
            crow = row;
            ccol = col;
        }
        try out.appendSlice(a, "\x1b[0m");

        if (st.suggestion.len > 0) {
            try out.appendSlice(a, req.theme.get(.suggestion));
            var si: usize = 0;
            while (si < st.suggestion.len) {
                const step = std.unicode.utf8ByteSequenceLength(st.suggestion[si]) catch 1;
                const end = @min(si + step, st.suggestion.len);
                const cp: u21 = if (end - si == step)
                    (std.unicode.utf8Decode(st.suggestion[si..end]) catch 0xfffd)
                else
                    0xfffd;
                si = end;
                const w = term.charWidth(cp);
                if (col + w > width) {
                    row += 1;
                    col = 0;
                }
                if (cp < 0x20) {
                    try out.append(a, ' ');
                } else {
                    var enc: [4]u8 = undefined;
                    const elen = std.unicode.utf8Encode(cp, &enc) catch 0;
                    try out.appendSlice(a, enc[0..elen]);
                }
                col += w;
                wrapped = false;
                if (col >= width) {
                    row += 1;
                    col = 0;
                    wrapped = true;
                }
            }
            try out.appendSlice(a, "\x1b[0m");
        }

        if (wrapped) try out.append(a, '\n');
        st.end_row = row;

        if (st.menu) |*menu| {
            row += try renderMenu(a, menu, width, req.theme.get(.suggestion), &out);
        } else if (st.search) |*search| {
            row += try renderSearch(a, search, width, req.theme.get(.suggestion), &out);
        }

        if (row > crow) try appendFmt(a, &out, "\x1b[{d}A", .{row - crow});
        try out.append(a, '\r');
        if (ccol > 0) try appendFmt(a, &out, "\x1b[{d}C", .{ccol});
        st.cursor_row = crow;
        term.writeAll(self.output, out.items) catch {};
    }
};

fn historyStep(st: *State, history: []const []const u8, dir: isize, use_prefix: bool) !void {
    const n = history.len;
    if (st.history_pos >= n) {
        st.history_pos = n;
        st.edited.clearRetainingCapacity();
        try st.edited.appendSlice(st.allocator, st.buf.items);
        st.allocator.free(st.prefix);
        st.prefix = if (use_prefix) try st.toUtf8() else try st.allocator.dupe(u8, "");
    }
    const current = try st.toUtf8();
    defer st.allocator.free(current);
    var i: isize = @intCast(st.history_pos);
    while (true) {
        i += dir;
        if (i < 0) return;
        const ui: usize = @intCast(i);
        if (ui >= n) {
            st.history_pos = n;
            try st.setBufFromSlice(st.edited.items, st.edited.items.len);
            return;
        }
        const cmd = history[ui];
        if (std.mem.startsWith(u8, cmd, st.prefix) and !std.mem.eql(u8, cmd, current)) {
            st.history_pos = ui;
            try st.setBufFromUtf8(cmd);
            return;
        }
    }
}

fn isWhitespace(c: u21) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isNonSpace(c: u21) bool {
    return !isWhitespace(c);
}

fn isWord(c: u21) bool {
    if (c == '_') return true;
    if (c < 128) return std.ascii.isAlphanumeric(@intCast(c));
    return true;
}

fn viClass(c: u21, big: bool) u8 {
    if (isWhitespace(c)) return 0;
    if (big or isWord(c)) return 1;
    return 2;
}

fn viNextWord(buf: []const u21, start: usize, big: bool) usize {
    const n = buf.len;
    var i = start;
    if (i >= n) return n;
    const c = viClass(buf[i], big);
    while (i < n and c != 0 and viClass(buf[i], big) == c) : (i += 1) {}
    while (i < n and viClass(buf[i], big) == 0) : (i += 1) {}
    return i;
}

fn viPrevWord(buf: []const u21, start: usize, big: bool) usize {
    var i = start;
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and viClass(buf[i], big) == 0) : (i -= 1) {}
    const c = viClass(buf[i], big);
    while (i > 0 and viClass(buf[i - 1], big) == c) : (i -= 1) {}
    return i;
}

fn viWordEnd(buf: []const u21, start: usize, big: bool) usize {
    const n = buf.len;
    var i = start;
    if (i + 1 >= n) return @min(i, n -| 1);
    i += 1;
    while (i + 1 < n and viClass(buf[i], big) == 0) : (i += 1) {}
    const c = viClass(buf[i], big);
    while (i + 1 < n and viClass(buf[i + 1], big) == c) : (i += 1) {}
    return i;
}

fn commonPrefix(allocator: std.mem.Allocator, items: []const Candidate) ![]u8 {
    if (items.len == 0) return allocator.dupe(u8, "");
    var prefix: std.ArrayList(u21) = .empty;
    defer prefix.deinit(allocator);
    try appendUtf8Codepoints(allocator, &prefix, items[0].insert);
    var other: std.ArrayList(u21) = .empty;
    defer other.deinit(allocator);
    for (items[1..]) |item| {
        other.clearRetainingCapacity();
        try appendUtf8Codepoints(allocator, &other, item.insert);
        var n: usize = 0;
        while (n < prefix.items.len and n < other.items.len and prefix.items[n] == other.items[n]) : (n += 1) {}
        prefix.shrinkRetainingCapacity(n);
    }
    return codepointsToUtf8(allocator, prefix.items);
}

fn lineStart(buf: []const u21, cur: usize) usize {
    var i = cur;
    while (i > 0) {
        i -= 1;
        if (buf[i] == '\n') return i + 1;
    }
    return 0;
}

fn lineEnd(buf: []const u21, cur: usize) usize {
    var i = cur;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == '\n') return i;
    }
    return buf.len;
}

fn wordLeft(buf: []const u21, start: usize, pred: *const fn (u21) bool) usize {
    var cur = start;
    while (cur > 0 and !pred(buf[cur - 1])) : (cur -= 1) {}
    while (cur > 0 and pred(buf[cur - 1])) : (cur -= 1) {}
    return cur;
}

fn wordRight(buf: []const u21, start: usize, pred: *const fn (u21) bool) usize {
    var cur = start;
    while (cur < buf.len and !pred(buf[cur])) : (cur += 1) {}
    while (cur < buf.len and pred(buf[cur])) : (cur += 1) {}
    return cur;
}

fn moveLine(st: *State, dir: isize) bool {
    const start = lineStart(st.buf.items, st.cursor);
    const col = st.cursor - start;
    if (dir < 0) {
        if (start == 0) return false;
        const prev_start = lineStart(st.buf.items, start - 1);
        st.cursor = @min(prev_start + col, start - 1);
    } else {
        const end = lineEnd(st.buf.items, st.cursor);
        if (end >= st.buf.items.len) return false;
        const next_end = lineEnd(st.buf.items, end + 1);
        st.cursor = @min(end + 1 + col, next_end);
    }
    return true;
}

fn applyMenuSelection(st: *State) !void {
    const menu = st.menu orelse return;
    if (menu.selected >= menu.items.items.len) return;
    const item = &menu.items.items[menu.selected];
    const start = @min(menu.start, st.cursor);
    const repl = try std.fmt.allocPrint(st.allocator, "{s}{s}", .{ item.insert, item.suffix });
    defer st.allocator.free(repl);
    removeRange(&st.buf, start, st.cursor);
    st.cursor = start;
    var i: usize = 0;
    while (i < repl.len) {
        const step = std.unicode.utf8ByteSequenceLength(repl[i]) catch 1;
        const end = @min(i + step, repl.len);
        const cp: u21 = if (end - i == step)
            (std.unicode.utf8Decode(repl[i..end]) catch 0xfffd)
        else
            0xfffd;
        try st.buf.insert(st.allocator, st.cursor, cp);
        st.cursor += 1;
        i = end;
    }
}

fn truncateWidth(allocator: std.mem.Allocator, s: []const u8, max_w: usize) !struct { text: []u8, w: usize } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + step, s.len);
        const cp: u21 = if (end - i == step)
            (std.unicode.utf8Decode(s[i..end]) catch 0xfffd)
        else
            0xfffd;
        const cw = term.charWidth(cp);
        if (w + cw > max_w) break;
        try out.appendSlice(allocator, s[i..end]);
        w += cw;
        i = end;
    }
    return .{ .text = try out.toOwnedSlice(allocator), .w = w };
}

fn renderMenu(allocator: std.mem.Allocator, menu: *Menu, raw_width: usize, dim: []const u8, out: *std.ArrayList(u8)) !usize {
    const max_rows: usize = 12;
    if (menu.items.items.len == 0) return 0;
    const width = @max(raw_width, 20);
    var has_desc = false;
    for (menu.items.items) |item| {
        if (item.desc.len > 0) {
            has_desc = true;
            break;
        }
    }
    var drawn: usize = 0;

    if (has_desc) {
        menu.cols = 1;
        menu.rows = menu.items.items.len;
        const total = menu.items.items.len;
        const vis = @min(total, max_rows);
        const top = if (menu.selected >= vis) @min(menu.selected + 1 - vis, total - vis) else 0;
        var colw: usize = 0;
        for (menu.items.items[top .. top + vis]) |item| {
            colw = @max(colw, term.strWidth(item.display));
        }
        colw = @min(colw, width / 2);

        for (top..top + vis) |idx| {
            const item = &menu.items.items[idx];
            try out.appendSlice(allocator, "\r\n");
            const disp = try truncateWidth(allocator, item.display, colw);
            defer allocator.free(disp.text);
            const pad = colw -| disp.w;
            const room = width -| (colw + 2);
            const desc = try truncateWidth(allocator, item.desc, room);
            defer allocator.free(desc.text);
            if (idx == menu.selected) {
                try out.appendSlice(allocator, "\x1b[7m");
                try out.appendSlice(allocator, disp.text);
                try out.appendNTimes(allocator, ' ', pad);
                if (desc.text.len > 0) {
                    try out.appendSlice(allocator, "  ");
                    try out.appendSlice(allocator, desc.text);
                }
                try out.appendSlice(allocator, "\x1b[0m");
            } else {
                try out.appendSlice(allocator, disp.text);
                try out.appendNTimes(allocator, ' ', pad);
                if (desc.text.len > 0) {
                    try out.appendSlice(allocator, "  ");
                    try out.appendSlice(allocator, dim);
                    try out.appendSlice(allocator, desc.text);
                    try out.appendSlice(allocator, "\x1b[0m");
                }
            }
            drawn += 1;
        }
        if (total > vis) {
            try appendFmt(allocator, out, "\r\n{s}({d}/{d})\x1b[0m", .{ dim, menu.selected + 1, total });
            drawn += 1;
        }
    } else {
        var max_w: usize = 1;
        for (menu.items.items) |item| {
            max_w = @max(max_w, term.strWidth(item.display));
        }
        const colw = @min(max_w + 2, width);
        const cols = @max(width / colw, 1);
        const rows = (menu.items.items.len + cols - 1) / cols;
        menu.cols = cols;
        menu.rows = rows;
        const sel_row = menu.selected % rows;
        const vis = @min(rows, max_rows);
        const top = if (sel_row >= vis) @min(sel_row + 1 - vis, rows - vis) else 0;
        for (top..top + vis) |r| {
            try out.appendSlice(allocator, "\r\n");
            for (0..cols) |col| {
                const idx = col * rows + r;
                if (idx >= menu.items.items.len) continue;
                const item = &menu.items.items[idx];
                const avail = if (col + 1 < cols) @max(colw -| 2, 1) else @max(width -| (col * colw), 1);
                const disp = try truncateWidth(allocator, item.display, avail);
                defer allocator.free(disp.text);
                if (idx == menu.selected) {
                    try out.appendSlice(allocator, "\x1b[7m");
                    try out.appendSlice(allocator, disp.text);
                    try out.appendSlice(allocator, "\x1b[0m");
                } else {
                    try out.appendSlice(allocator, disp.text);
                }
                if (col + 1 < cols) {
                    const pad = colw -| disp.w;
                    try out.appendNTimes(allocator, ' ', pad);
                }
            }
            drawn += 1;
        }
        if (rows > vis) {
            try appendFmt(allocator, out, "\r\n{s}({d}/{d})\x1b[0m", .{ dim, menu.selected + 1, menu.items.items.len });
            drawn += 1;
        }
    }
    return drawn;
}

fn fuzzyScore(allocator: std.mem.Allocator, cmd: []const u8, query: []const u8) !?i32 {
    if (query.len == 0) return 0;
    const lc = try allocator.alloc(u8, cmd.len);
    defer allocator.free(lc);
    for (cmd, 0..) |b, i| lc[i] = std.ascii.toLower(b);

    const lq = try allocator.alloc(u8, query.len);
    defer allocator.free(lq);
    for (query, 0..) |b, i| lq[i] = std.ascii.toLower(b);

    if (std.mem.indexOf(u8, lc, lq)) |pos| {
        const prefix_bonus: i32 = if (pos == 0) 500 else 0;
        const len_penalty: i32 = @intCast(@min(lc.len -| lq.len, 200));
        return 10_000 + prefix_bonus - @as(i32, @intCast(@min(pos, 500))) - len_penalty;
    }

    var qi: usize = 0;
    var score: i32 = 1_000;
    var prev_match: ?usize = null;
    var prev_char: ?u8 = null;
    for (lc, 0..) |c, ci| {
        if (qi < lq.len and c == lq[qi]) {
            if (prev_match) |pm| {
                if (pm == ci -| 1) score += 40;
            }
            if (ci == 0 or (prev_char != null and switch (prev_char.?) {
                ' ', '/', '-', '_', '.' => true,
                else => false,
            })) {
                score += 25;
            }
            prev_match = ci;
            qi += 1;
        }
        prev_char = c;
    }
    if (qi == lq.len) {
        return score - @as(i32, @intCast(@min(lc.len, 300)));
    }
    return null;
}

const ScoredMatch = struct {
    score: i32,
    idx: usize,
    cmd: []const u8,
};

fn scoredLessThan(_: void, a: ScoredMatch, b: ScoredMatch) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.idx > b.idx;
}

fn searchHistory(allocator: std.mem.Allocator, history: []const []const u8, query: []const u8) !std.ArrayList([]u8) {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var scored: std.ArrayList(ScoredMatch) = .empty;
    defer scored.deinit(allocator);

    var i = history.len;
    while (i > 0) {
        i -= 1;
        const cmd = history[i];
        if (seen.contains(cmd)) continue;
        try seen.put(allocator, cmd, {});
        if (try fuzzyScore(allocator, cmd, query)) |sc| {
            try scored.append(allocator, .{ .score = sc, .idx = i, .cmd = cmd });
        }
    }
    std.mem.sort(ScoredMatch, scored.items, {}, scoredLessThan);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |m| allocator.free(m);
        out.deinit(allocator);
    }
    for (scored.items) |m| {
        try out.append(allocator, try allocator.dupe(u8, m.cmd));
    }
    return out;
}

fn renderSearch(allocator: std.mem.Allocator, search: *const Search, raw_width: usize, dim: []const u8, out: *std.ArrayList(u8)) !usize {
    const max_rows: usize = 10;
    if (search.matches.items.len == 0) return 0;
    const width = @max(raw_width, 20);
    const total = search.matches.items.len;
    const vis = @min(total, max_rows);
    const top = if (search.selected >= vis) @min(search.selected + 1 - vis, total - vis) else 0;
    var drawn: usize = 0;

    for (top..top + vis) |idx| {
        const single = try replaceNewlines(allocator, search.matches.items[idx]);
        defer allocator.free(single);
        const disp = try truncateWidth(allocator, single, width -| 2);
        defer allocator.free(disp.text);
        try out.appendSlice(allocator, "\r\n");
        if (idx == search.selected) {
            const pad = width -| (2 + disp.w);
            try out.appendSlice(allocator, "\x1b[7m> ");
            try out.appendSlice(allocator, disp.text);
            try out.appendNTimes(allocator, ' ', pad);
            try out.appendSlice(allocator, "\x1b[0m");
        } else {
            try out.appendSlice(allocator, "  ");
            try out.appendSlice(allocator, disp.text);
        }
        drawn += 1;
    }
    if (total > vis) {
        try appendFmt(allocator, out, "\r\n{s}({d}/{d})\x1b[0m", .{ dim, search.selected + 1, total });
        drawn += 1;
    }
    return drawn;
}

fn replaceNewlines(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |b| {
        if (b == '\n') {
            try out.appendSlice(allocator, " \xe2\x86\xb5 ");
        } else {
            try out.append(allocator, b);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn removeRange(list: *std.ArrayList(u21), start: usize, end: usize) void {
    if (start >= end or start >= list.items.len) return;
    const e = @min(end, list.items.len);
    const tail = list.items.len - e;
    if (tail > 0) {
        std.mem.copyForwards(u21, list.items[start .. start + tail], list.items[e..]);
    }
    list.shrinkRetainingCapacity(list.items.len - (e - start));
}

fn appendUtf8Codepoints(allocator: std.mem.Allocator, out: *std.ArrayList(u21), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + step, s.len);
        const cp: u21 = if (end - i == step)
            (std.unicode.utf8Decode(s[i..end]) catch 0xfffd)
        else
            0xfffd;
        try out.append(allocator, cp);
        i = end;
    }
}

fn codepointsToUtf8(allocator: std.mem.Allocator, cps: []const u21) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var enc: [4]u8 = undefined;
    for (cps) |cp| {
        const len = std.unicode.utf8Encode(cp, &enc) catch 0;
        try out.appendSlice(allocator, enc[0..len]);
    }
    return try out.toOwnedSlice(allocator);
}

fn popUtf8Char(buf: *std.ArrayList(u8)) void {
    if (buf.items.len == 0) return;
    var i = buf.items.len - 1;
    while (i > 0 and (buf.items[i] & 0xc0) == 0x80) : (i -= 1) {}
    buf.shrinkRetainingCapacity(i);
}

fn popUtf8Word(buf: *std.ArrayList(u8)) void {
    while (buf.items.len > 0 and std.ascii.isWhitespace(buf.items[buf.items.len - 1])) popUtf8Char(buf);
    while (buf.items.len > 0 and !std.ascii.isWhitespace(buf.items[buf.items.len - 1])) popUtf8Char(buf);
}

fn appendFmt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(s);
    try out.appendSlice(allocator, s);
}

test "menu navigation and cancel" {
    const a = std.testing.allocator;
    var ed = Editor.init(a, -1, -1);
    defer ed.deinit();

    var st = try State.init(a, "$ ", "", 0);
    defer st.deinit();
    try st.setBufFromUtf8("git ");

    var items: std.ArrayList(Candidate) = .empty;
    try items.append(a, .{
        .insert = try a.dupe(u8, "add"),
        .display = try a.dupe(u8, "add"),
        .desc = try a.dupe(u8, ""),
        .suffix = try a.dupe(u8, " "),
    });
    try items.append(a, .{
        .insert = try a.dupe(u8, "branch"),
        .display = try a.dupe(u8, "branch"),
        .desc = try a.dupe(u8, ""),
        .suffix = try a.dupe(u8, " "),
    });
    try items.append(a, .{
        .insert = try a.dupe(u8, "commit"),
        .display = try a.dupe(u8, "commit"),
        .desc = try a.dupe(u8, ""),
        .suffix = try a.dupe(u8, " "),
    });

    var orig: std.ArrayList(u21) = .empty;
    try orig.appendSlice(a, st.buf.items);

    st.menu = .{
        .start = 4,
        .orig_buf = orig,
        .orig_cursor = st.cursor,
        .items = items,
        .selected = 0,
        .cols = 1,
        .rows = 3,
    };
    try applyMenuSelection(&st);
    {
        const s = try st.toUtf8();
        defer a.free(s);
        try std.testing.expectEqualStrings("git add ", s);
    }

    var theme = try Theme.initDefault(a);
    defer theme.deinit();
    var dummy: u8 = 0;
    const req = Request{
        .prompt = "$ ",
        .continuation = "> ",
        .is_complete = .{
            .ctx = &dummy,
            .call = struct {
                fn f(_: *anyopaque, _: []const u8) bool {
                    return true;
                }
            }.f,
        },
        .theme = &theme,
    };

    try std.testing.expect((try ed.handleMenu(&st, .tab, &req)) == null);
    {
        const s = try st.toUtf8();
        defer a.free(s);
        try std.testing.expectEqualStrings("git branch ", s);
    }

    try std.testing.expect((try ed.handleMenu(&st, .back_tab, &req)) == null);
    {
        const s = try st.toUtf8();
        defer a.free(s);
        try std.testing.expectEqualStrings("git add ", s);
    }

    try std.testing.expect((try ed.handleMenu(&st, .esc, &req)) == null);
    try std.testing.expect(st.menu == null);
    {
        const s = try st.toUtf8();
        defer a.free(s);
        try std.testing.expectEqualStrings("git ", s);
    }
}

test "menu renders highlight and scrolls" {
    const a = std.testing.allocator;
    var items: std.ArrayList(Candidate) = .empty;
    for (0..20) |i| {
        try items.append(a, .{
            .insert = try std.fmt.allocPrint(a, "item{d}", .{i}),
            .display = try std.fmt.allocPrint(a, "item{d}", .{i}),
            .desc = try std.fmt.allocPrint(a, "desc {d}", .{i}),
            .suffix = try a.dupe(u8, ""),
        });
    }
    var menu = Menu{
        .items = items,
        .selected = 15,
        .cols = 1,
        .rows = 20,
    };
    defer menu.deinit(a);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const rows = try renderMenu(a, &menu, 80, "\x1b[90m", &out);
    try std.testing.expectEqual(@as(usize, 13), rows);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[7mitem15") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "(16/20)") != null);
}

test "fuzzy history search ranks and dedups" {
    const a = std.testing.allocator;
    const hist = [_][]const u8{
        "git status",
        "cargo test --release",
        "git commit -m 'init'",
        "git status",
        "echo hello",
    };
    var all = try searchHistory(a, &hist, "");
    defer {
        for (all.items) |m| a.free(m);
        all.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 4), all.items.len);
    try std.testing.expectEqualStrings("echo hello", all.items[0]);
    try std.testing.expectEqualStrings("git status", all.items[1]);
    try std.testing.expectEqualStrings("git commit -m 'init'", all.items[2]);
    try std.testing.expectEqualStrings("cargo test --release", all.items[3]);

    var m = try searchHistory(a, &hist, "ctr");
    defer {
        for (m.items) |s| a.free(s);
        m.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 1), m.items.len);
    try std.testing.expectEqualStrings("cargo test --release", m.items[0]);

    var m2 = try searchHistory(a, &hist, "git");
    defer {
        for (m2.items) |s| a.free(s);
        m2.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 2), m2.items.len);
    try std.testing.expectEqualStrings("git status", m2.items[0]);
    try std.testing.expectEqualStrings("git commit -m 'init'", m2.items[1]);
}

test "search renders list and scrolls" {
    const a = std.testing.allocator;
    var s = Search{ .selected = 12 };
    defer s.deinit(a);
    try s.query.appendSlice(a, "cmd");
    for (0..15) |i| {
        try s.matches.append(a, try std.fmt.allocPrint(a, "cmd {d}", .{i}));
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const rows = try renderSearch(a, &s, 60, "\x1b[90m", &out);
    try std.testing.expectEqual(@as(usize, 11), rows);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[7m> cmd 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "(13/15)") != null);
}
