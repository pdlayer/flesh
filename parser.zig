//! Recursive-descent parser for the flesh shell language (POSIX + bash extensions).
//! One parser serves both execution and interactive syntax highlighting.

const std = @import("std");
const ast = @import("ast.zig");

pub const Span = ast.Span;
pub const Program = ast.Program;
pub const ListItem = ast.ListItem;
pub const AndOr = ast.AndOr;
pub const AndOrRest = ast.AndOrRest;
pub const AndOrOp = ast.AndOrOp;
pub const Pipeline = ast.Pipeline;
pub const Command = ast.Command;
pub const FunctionDef = ast.FunctionDef;
pub const SimpleCommand = ast.SimpleCommand;
pub const Assignment = ast.Assignment;
pub const IfBranch = ast.IfBranch;
pub const CompoundCommand = ast.CompoundCommand;
pub const CondExpr = ast.CondExpr;
pub const LoopKind = ast.LoopKind;
pub const CaseArm = ast.CaseArm;
pub const CaseEnd = ast.CaseEnd;
pub const Redirect = ast.Redirect;
pub const RedirOp = ast.RedirOp;
pub const Word = ast.Word;
pub const WordPart = ast.WordPart;
pub const Param = ast.Param;
pub const ParamOp = ast.ParamOp;
pub const ReplaceMode = ast.ReplaceMode;
pub const isName = ast.isName;

pub const Error = error{
    SyntaxError,
    OutOfMemory,
};

pub const ParseDiag = struct {
    message: []u8 = &.{},
    /// Byte offset where the problem was found.
    pos: usize = 0,
    /// True when input ended before the construct was finished.
    incomplete: bool = false,

    pub fn deinit(self: *ParseDiag, allocator: std.mem.Allocator) void {
        if (self.message.len > 0) allocator.free(self.message);
        self.message = &.{};
    }
};

/// Bash syntax the parser accepts, switched on with `set -o` options.
pub const Features = struct {
    dbracket: bool = false,
    arrays: bool = false,
    herestring: bool = false,
    subst: bool = false,
    procsubst: bool = false,
    arithfor: bool = false,
    extglob: bool = false,
    ampredir: bool = false,
};

/// What a piece of source text is, as far as highlighting cares.
pub const TokenKind = enum {
    keyword,
    operator,
    redirect,
    command,
    argument,
    assignment,
    string,
    variable,
    substitution,
    comment,
};

pub const Token = struct {
    span: Span,
    kind: TokenKind,
};

const reserved_words = [_][]const u8{
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "select", "{", "}", "!",
};

const AliasGuard = struct {
    name: []u8,
    end: usize,
};

const HeredocJump = struct {
    nl: usize,
    @"resume": usize,
};

pub const Parser = struct {
    /// General allocator for parser scratch state, tokens, and diagnostics.
    gpa: std.mem.Allocator,
    /// Arena allocator for all AST nodes and AST strings.
    arena: std.mem.Allocator,
    /// Mutable source buffer (aliases are spliced directly into it).
    s: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    heredoc_jump: ?HeredocJump = null,
    aliases: ?*const std.StringHashMapUnmanaged([]u8) = null,
    alias_guard: std.ArrayList(AliasGuard) = .empty,
    alias_next_from: ?usize = null,
    tokens: ?std.ArrayList(Token) = null,
    features: Features = .{},
    line_cache_pos: usize = 0,
    line_cache_line: usize = 1,
    in_dquote: bool = false,
    diag: ParseDiag = .{},

    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, src: []const u8) !Parser {
        var s: std.ArrayList(u8) = .empty;
        errdefer s.deinit(gpa);
        try s.appendSlice(gpa, src);
        return .{
            .gpa = gpa,
            .arena = arena,
            .s = s,
        };
    }

    pub fn initWithTokens(gpa: std.mem.Allocator, arena: std.mem.Allocator, src: []const u8) !Parser {
        var p = try init(gpa, arena, src);
        p.tokens = .empty;
        return p;
    }

    pub fn deinit(self: *Parser) void {
        self.s.deinit(self.gpa);
        for (self.alias_guard.items) |g| self.gpa.free(g.name);
        self.alias_guard.deinit(self.gpa);
        if (self.tokens) |*t| t.deinit(self.gpa);
        self.diag.deinit(self.gpa);
    }

    pub fn setFeatures(self: *Parser, f: Features) void {
        self.features = f;
    }

    pub fn setAliases(self: *Parser, aliases: ?*const std.StringHashMapUnmanaged([]u8)) void {
        self.aliases = aliases;
    }

    pub fn takeTokens(self: *Parser) ![]Token {
        if (self.tokens) |*t| {
            return try t.toOwnedSlice(self.gpa);
        }
        return try self.gpa.alloc(Token, 0);
    }

    pub fn getPos(self: *const Parser) usize {
        return self.pos;
    }

    /// 1-based line number of a byte offset, for diagnostics.
    pub fn lineOf(self: *const Parser, byte_pos: usize) usize {
        const end = @min(byte_pos, self.s.items.len);
        var line: usize = 1;
        for (self.s.items[0..end]) |c| {
            if (c == '\n') line += 1;
        }
        return line;
    }

    fn currentLine(self: *Parser) usize {
        var p = self.line_cache_pos;
        var line = self.line_cache_line;
        if (self.pos < p) {
            p = 0;
            line = 1;
        }
        const end = @min(self.pos, self.s.items.len);
        for (self.s.items[p..end]) |c| {
            if (c == '\n') line += 1;
        }
        self.line_cache_pos = end;
        self.line_cache_line = line;
        return line;
    }

    fn mark(self: *Parser, start: usize, end: usize, kind: TokenKind) !void {
        if (self.tokens) |*t| {
            if (end > start) {
                try t.append(self.gpa, .{ .span = .{ .start = start, .end = end }, .kind = kind });
            }
        }
    }

    fn consume(self: *Parser, n: usize, kind: TokenKind) !void {
        try self.mark(self.pos, self.pos + n, kind);
        self.pos += n;
    }

    fn subParser(self: *const Parser, src: []const u8) !Parser {
        var p = try Parser.init(self.gpa, self.arena, src);
        p.aliases = self.aliases;
        p.features = self.features;
        return p;
    }

    fn propagateDiag(self: *Parser, sub: *Parser) Error {
        self.diag.deinit(self.gpa);
        self.diag = .{
            .message = sub.diag.message,
            .pos = self.pos,
            .incomplete = sub.diag.incomplete,
        };
        sub.diag.message = &.{};
        return error.SyntaxError;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) Error {
        self.diag.deinit(self.gpa);
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        self.diag = .{
            .message = msg,
            .pos = self.pos,
            .incomplete = self.atEnd(),
        };
        return error.SyntaxError;
    }

    fn failAt(self: *Parser, byte_pos: usize, incomplete: bool, comptime fmt: []const u8, args: anytype) Error {
        self.diag.deinit(self.gpa);
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        self.diag = .{
            .message = msg,
            .pos = byte_pos,
            .incomplete = incomplete,
        };
        return error.SyntaxError;
    }

    fn unexpected(self: *Parser) Error {
        const c = self.peek() orelse return self.fail("unexpected end of file", .{});
        if (c == '\n') return self.fail("unexpected newline", .{});
        if (self.reservedHere()) |w| {
            return self.fail("unexpected '{s}'", .{w});
        }
        return self.fail("unexpected '{c}'", .{c});
    }

    // ---- cursor helpers ----

    fn atEnd(self: *const Parser) bool {
        return self.pos >= self.s.items.len;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.s.items.len) return null;
        return self.s.items[self.pos];
    }

    fn peekAt(self: *const Parser, n: usize) ?u8 {
        const idx = self.pos + n;
        if (idx >= self.s.items.len) return null;
        return self.s.items[idx];
    }

    fn startsWith(self: *const Parser, t: []const u8) bool {
        if (self.pos + t.len > self.s.items.len) return false;
        return std.mem.eql(u8, self.s.items[self.pos .. self.pos + t.len], t);
    }

    fn isDelim(c: ?u8) bool {
        const ch = c orelse return true;
        return switch (ch) {
            ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '>' => true,
            else => false,
        };
    }

    fn wordAt(self: *const Parser, w: []const u8) bool {
        return self.startsWith(w) and isDelim(self.peekAt(w.len));
    }

    fn reservedHere(self: *const Parser) ?[]const u8 {
        for (reserved_words) |w| {
            if (self.wordAt(w)) return w;
        }
        return null;
    }

    fn atStop(self: *const Parser, stops: []const []const u8) bool {
        for (stops) |st| {
            if (std.mem.eql(u8, st, ")")) {
                if (self.peek() == ')') return true;
            } else if (std.mem.eql(u8, st, ";;")) {
                if (self.startsWith(";;") or self.startsWith(";&")) return true;
            } else {
                if (self.wordAt(st)) return true;
            }
        }
        return false;
    }

    fn skipBlanks(self: *Parser) !void {
        while (true) {
            const c = self.peek() orelse return;
            switch (c) {
                ' ', '\t' => self.pos += 1,
                '\\' => {
                    if (self.peekAt(1) == '\n') {
                        self.pos += 2;
                    } else return;
                },
                '#' => {
                    const start = self.pos;
                    while (self.peek()) |ch| {
                        if (ch == '\n') break;
                        self.pos += 1;
                    }
                    try self.mark(start, self.pos, .comment);
                },
                else => return,
            }
        }
    }

    fn skipSpaceAndNewlines(self: *Parser) !void {
        while (true) {
            try self.skipBlanks();
            if (self.peek() == '\n') {
                self.newline();
            } else return;
        }
    }

    fn newline(self: *Parser) void {
        if (self.heredoc_jump) |j| {
            if (j.nl == self.pos) {
                self.pos = j.@"resume";
                self.heredoc_jump = null;
                return;
            }
        }
        self.pos += 1;
    }

    fn expectReserved(self: *Parser, w: []const u8) Error!void {
        try self.skipSpaceAndNewlines();
        if (self.wordAt(w)) {
            try self.consume(w.len, .keyword);
            return;
        }
        if (self.atEnd()) {
            return self.fail("unexpected end of file (expecting '{s}')", .{w});
        }
        _ = self.unexpected() catch {};
        const old_msg = self.diag.message;
        const combined = try std.fmt.allocPrint(self.gpa, "{s} (expecting '{s}')", .{ old_msg, w });
        if (old_msg.len > 0) self.gpa.free(old_msg);
        self.diag.message = combined;
        return error.SyntaxError;
    }

    // ---- public entry points ----

    /// Parses everything up to the end of the input.
    pub fn parseAll(self: *Parser) Error!Program {
        var items: std.ArrayList(ListItem) = .empty;
        while (try self.nextCommand()) |p| {
            try items.appendSlice(self.arena, p.items);
        }
        return .{ .items = try items.toOwnedSlice(self.arena) };
    }

    /// Parses one complete command line.
    pub fn nextCommand(self: *Parser) Error!?Program {
        try self.skipSpaceAndNewlines();
        if (self.atEnd()) return null;

        var items: std.ArrayList(ListItem) = .empty;
        while (true) {
            const and_or = try self.parseAndOr();
            try self.skipBlanks();
            var background = false;
            if (self.peek()) |c| {
                switch (c) {
                    '&' => {
                        try self.consume(1, .operator);
                        background = true;
                    },
                    ';' => {
                        const nxt = self.peekAt(1);
                        if (nxt != ';' and nxt != '&') {
                            try self.consume(1, .operator);
                        } else {
                            return self.fail("unexpected ';'", .{});
                        }
                    },
                    '\n' => {},
                    else => return self.fail("unexpected '{c}'", .{c}),
                }
            }
            try items.append(self.arena, .{ .and_or = and_or, .background = background });
            try self.skipBlanks();
            if (self.peek()) |c| {
                if (c == '\n') {
                    self.newline();
                    return .{ .items = try items.toOwnedSlice(self.arena) };
                }
            } else {
                return .{ .items = try items.toOwnedSlice(self.arena) };
            }
        }
    }

    // ---- grammar ----

    fn parseList(self: *Parser, stops: []const []const u8, allow_empty: bool) Error!Program {
        var items: std.ArrayList(ListItem) = .empty;
        while (true) {
            try self.skipSpaceAndNewlines();
            if (self.atEnd()) return self.fail("unexpected end of file", .{});
            if (self.atStop(stops)) {
                if (items.items.len == 0 and !allow_empty) {
                    return self.unexpected();
                }
                return .{ .items = try items.toOwnedSlice(self.arena) };
            }
            const and_or = try self.parseAndOr();
            try self.skipBlanks();
            var background = false;
            if (self.peek()) |c| {
                switch (c) {
                    '&' => {
                        try self.consume(1, .operator);
                        background = true;
                    },
                    ';' => {
                        const nxt = self.peekAt(1);
                        if (nxt != ';' and nxt != '&') {
                            try self.consume(1, .operator);
                        }
                    },
                    '\n' => self.newline(),
                    else => {},
                }
            }
            try items.append(self.arena, .{ .and_or = and_or, .background = background });
        }
    }

    fn parseAndOr(self: *Parser) Error!AndOr {
        const first = try self.parsePipeline();
        var rest: std.ArrayList(AndOrRest) = .empty;
        while (true) {
            try self.skipBlanks();
            const op: AndOrOp = if (self.startsWith("&&"))
                .@"and"
            else if (self.startsWith("||"))
                .@"or"
            else
                break;
            try self.consume(2, .operator);
            try self.skipSpaceAndNewlines();
            try rest.append(self.arena, .{ .op = op, .pipeline = try self.parsePipeline() });
        }
        return .{
            .first = first,
            .rest = try rest.toOwnedSlice(self.arena),
        };
    }

    fn parsePipeline(self: *Parser) Error!Pipeline {
        try self.skipBlanks();
        var negated = false;
        while (self.wordAt("!")) {
            try self.consume(1, .keyword);
            negated = !negated;
            try self.skipBlanks();
        }
        var timed = false;
        var timed_posix = false;
        if (self.wordAt("time")) {
            try self.consume(4, .keyword);
            timed = true;
            try self.skipBlanks();
            if (self.startsWith("-p") and isDelim(self.peekAt(2))) {
                try self.consume(2, .operator);
                timed_posix = true;
                try self.skipBlanks();
            }
        }
        var commands: std.ArrayList(Command) = .empty;
        var pipe_stderr: std.ArrayList(bool) = .empty;
        const empty_time = timed and (self.atEnd() or blk: {
            const c = self.peek() orelse break :blk true;
            break :blk c == '\n' or c == ';' or c == '&' or c == ')' or c == '}';
        });
        if (!empty_time) {
            try commands.append(self.arena, try self.parseCommand());
            while (true) {
                try self.skipBlanks();
                if (self.peek() == '|' and self.peekAt(1) != '|') {
                    const both = self.features.ampredir and self.peekAt(1) == '&';
                    try self.consume(if (both) 2 else 1, .operator);
                    try self.skipSpaceAndNewlines();
                    try pipe_stderr.append(self.arena, both);
                    try commands.append(self.arena, try self.parseCommand());
                } else {
                    break;
                }
            }
        }
        return .{
            .negated = negated,
            .timed = timed,
            .timed_posix = timed_posix,
            .commands = try commands.toOwnedSlice(self.arena),
            .pipe_stderr = try pipe_stderr.toOwnedSlice(self.arena),
        };
    }

    fn expandAliasHere(self: *Parser) !bool {
        const aliases = self.aliases orelse return false;
        if (aliases.count() == 0) return false;

        // Prune expired guards.
        var wi: usize = 0;
        for (self.alias_guard.items) |g| {
            if (g.end > self.pos) {
                self.alias_guard.items[wi] = g;
                wi += 1;
            } else {
                self.gpa.free(g.name);
            }
        }
        self.alias_guard.shrinkRetainingCapacity(wi);

        const start = self.pos;
        var end = start;
        while (end < self.s.items.len and !isDelim(self.s.items[end])) {
            switch (self.s.items[end]) {
                '\'', '"', '\\', '$', '`' => return false,
                else => {},
            }
            end += 1;
        }
        if (end == start) return false;

        const name = self.s.items[start..end];
        for (self.alias_guard.items) |g| {
            if (std.mem.eql(u8, g.name, name)) return false;
        }
        const value = aliases.get(name) orelse return false;

        const name_dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_dup);

        const old_len = end - start;
        const new_len = value.len;
        const shift = struct {
            fn f(p: usize, e: usize, ol: usize, nl: usize) usize {
                if (p >= e) return p + nl - ol;
                return p;
            }
        }.f;

        if (self.heredoc_jump) |j| {
            self.heredoc_jump = .{
                .nl = shift(j.nl, end, old_len, new_len),
                .@"resume" = shift(j.@"resume", end, old_len, new_len),
            };
        }
        for (self.alias_guard.items) |*g| {
            g.end = shift(g.end, end, old_len, new_len);
        }
        if (self.alias_next_from) |nf| {
            self.alias_next_from = shift(nf, end, old_len, new_len);
        }

        try self.s.replaceRange(self.gpa, start, old_len, value);
        try self.alias_guard.append(self.gpa, .{ .name = name_dup, .end = start + new_len });
        if (new_len > 0 and (value[new_len - 1] == ' ' or value[new_len - 1] == '\t')) {
            self.alias_next_from = start + new_len;
        }
        return true;
    }

    fn parseCommand(self: *Parser) Error!Command {
        try self.skipBlanks();
        self.alias_next_from = null;
        var guard: usize = 0;
        while (guard < 100 and try self.expandAliasHere()) : (guard += 1) {
            try self.skipBlanks();
        }
        const c = self.peek() orelse return self.fail("unexpected end of file", .{});
        if (c == '(') {
            if (self.features.arithfor and self.peekAt(1) == '(') {
                const save = self.pos;
                const tok_len = if (self.tokens) |t| t.items.len else 0;
                self.pos += 2;
                if (try self.tryReadArithText()) |text| {
                    defer self.gpa.free(text);
                    const cc = try self.arena.create(CompoundCommand);
                    cc.* = .{ .arith = try self.arithWord(text) };
                    const redirects = try self.parseRedirects();
                    return .{ .compound = .{ .cmd = cc, .redirects = redirects } };
                }
                self.pos = save;
                if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
            }
            try self.consume(1, .operator);
            const body = try self.parseList(&.{")"}, false);
            try self.consume(1, .operator);
            const redirects = try self.parseRedirects();
            const cc = try self.arena.create(CompoundCommand);
            cc.* = .{ .subshell = body };
            return .{ .compound = .{ .cmd = cc, .redirects = redirects } };
        }
        switch (c) {
            ';', '&', '|', ')', '\n' => return self.unexpected(),
            else => {},
        }
        if (self.features.dbracket and self.wordAt("[[")) {
            const cc = try self.arena.create(CompoundCommand);
            cc.* = try self.parseCond();
            const redirects = try self.parseRedirects();
            return .{ .compound = .{ .cmd = cc, .redirects = redirects } };
        }
        if (self.wordAt("function")) {
            if (try self.tryParseFunctionKw()) |f| return f;
        }
        const kw = self.reservedHere() orelse return self.parseSimple();
        const cc = try self.arena.create(CompoundCommand);
        if (std.mem.eql(u8, kw, "{")) {
            try self.consume(1, .keyword);
            const body = try self.parseList(&.{"}"}, false);
            try self.expectReserved("}");
            cc.* = .{ .brace = body };
        } else if (std.mem.eql(u8, kw, "if")) {
            cc.* = try self.parseIf();
        } else if (std.mem.eql(u8, kw, "while")) {
            cc.* = try self.parseLoop(.@"while");
        } else if (std.mem.eql(u8, kw, "until")) {
            cc.* = try self.parseLoop(.until);
        } else if (std.mem.eql(u8, kw, "for")) {
            cc.* = try self.parseFor();
        } else if (std.mem.eql(u8, kw, "select")) {
            cc.* = try self.parseSelect();
        } else if (std.mem.eql(u8, kw, "case")) {
            cc.* = try self.parseCase();
        } else {
            return self.unexpected();
        }
        const redirects = try self.parseRedirects();
        return .{ .compound = .{ .cmd = cc, .redirects = redirects } };
    }

    fn tryParseFunctionKw(self: *Parser) Error!?Command {
        const start = self.pos;
        const tok_len = if (self.tokens) |t| t.items.len else 0;
        try self.consume(8, .keyword);
        try self.skipBlanks();
        const name_start = self.pos;
        while (self.peek()) |ch| {
            if (ch == '_' or std.ascii.isAlphanumeric(ch)) {
                self.pos += 1;
            } else break;
        }
        const name_slice = self.s.items[name_start..self.pos];
        const ok_after = if (self.peek()) |ch| switch (ch) {
            ' ', '\t', '\n', '(', '{', ';', '&', '|' => true,
            else => false,
        } else true;
        if (!isName(name_slice) or !ok_after) {
            self.pos = start;
            if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
            return null;
        }
        const name = try self.arena.dupe(u8, name_slice);
        try self.mark(name_start, self.pos, .command);
        try self.skipBlanks();
        var has_parens = false;
        if (self.peek() == '(') {
            const p_save = self.pos;
            self.pos += 1;
            try self.skipBlanks();
            if (self.peek() == ')') {
                self.pos += 1;
                try self.mark(p_save, p_save + 1, .operator);
                try self.mark(self.pos - 1, self.pos, .operator);
                has_parens = true;
            } else {
                self.pos = p_save;
            }
        }
        try self.skipSpaceAndNewlines();
        const starts_compound = self.peek() == '(' or
            (self.features.dbracket and self.wordAt("[[")) or
            blk: {
                const r = self.reservedHere() orelse break :blk false;
                break :blk std.mem.eql(u8, r, "{") or
                    std.mem.eql(u8, r, "if") or
                    std.mem.eql(u8, r, "while") or
                    std.mem.eql(u8, r, "until") or
                    std.mem.eql(u8, r, "for") or
                    std.mem.eql(u8, r, "select") or
                    std.mem.eql(u8, r, "case");
            };
        if (!has_parens and !starts_compound) {
            self.pos = start;
            if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
            return null;
        }
        const body = try self.parseCommand();
        if (body != .compound) {
            return self.fail("function body must be a compound command", .{});
        }
        const source = try self.arena.dupe(u8, self.s.items[start..self.pos]);
        const fd = try self.arena.create(FunctionDef);
        fd.* = .{ .name = name, .body = body, .source = source };
        return .{ .function_def = fd };
    }

    fn parseRedirects(self: *Parser) Error![]Redirect {
        var out: std.ArrayList(Redirect) = .empty;
        while (true) {
            try self.skipBlanks();
            if (try self.tryParseRedirect()) |r| {
                try out.append(self.arena, r);
            } else {
                return try out.toOwnedSlice(self.arena);
            }
        }
    }

    fn parseIf(self: *Parser) Error!CompoundCommand {
        try self.consume(2, .keyword);
        var branches: std.ArrayList(IfBranch) = .empty;
        var otherwise: ?Program = null;
        while (true) {
            const cond = try self.parseList(&.{"then"}, false);
            try self.expectReserved("then");
            const body = try self.parseList(&.{ "elif", "else", "fi" }, false);
            try branches.append(self.arena, .{ .cond = cond, .body = body });
            if (self.wordAt("elif")) {
                try self.consume(4, .keyword);
                continue;
            }
            if (self.wordAt("else")) {
                try self.consume(4, .keyword);
                otherwise = try self.parseList(&.{"fi"}, false);
            }
            try self.expectReserved("fi");
            return .{ .@"if" = .{
                .branches = try branches.toOwnedSlice(self.arena),
                .otherwise = otherwise,
            } };
        }
    }

    fn parseLoop(self: *Parser, kind: LoopKind) Error!CompoundCommand {
        try self.consume(5, .keyword);
        const cond = try self.parseList(&.{"do"}, false);
        try self.expectReserved("do");
        const body = try self.parseList(&.{"done"}, false);
        try self.expectReserved("done");
        return .{ .loop = .{ .kind = kind, .cond = cond, .body = body } };
    }

    fn parseFor(self: *Parser) Error!CompoundCommand {
        try self.consume(3, .keyword);
        try self.skipBlanks();
        if (self.features.arithfor and self.startsWith("((")) {
            return self.parseArithFor();
        }
        const start = self.pos;
        while (self.peek()) |c| {
            if (c == '_' or std.ascii.isAlphanumeric(c)) {
                self.pos += 1;
            } else break;
        }
        const var_name = try self.arena.dupe(u8, self.s.items[start..self.pos]);
        try self.mark(start, self.pos, .assignment);
        if (!isName(var_name)) {
            return self.fail("bad for loop variable '{s}'", .{var_name});
        }
        try self.skipSpaceAndNewlines();
        var words: ?[]Word = null;
        if (self.wordAt("in")) {
            try self.consume(2, .keyword);
            var list: std.ArrayList(Word) = .empty;
            while (true) {
                try self.skipBlanks();
                const ch = self.peek() orelse return self.fail("unexpected end of file", .{});
                if (ch == ';') {
                    try self.consume(1, .operator);
                    break;
                } else if (ch == '\n') {
                    self.newline();
                    break;
                } else {
                    const w = try self.parseWord();
                    try self.mark(w.span.start, w.span.end, .argument);
                    try list.append(self.arena, w);
                }
            }
            words = try list.toOwnedSlice(self.arena);
        } else {
            if (self.peek() == ';') self.pos += 1;
        }
        try self.expectReserved("do");
        const body = try self.parseList(&.{"done"}, false);
        try self.expectReserved("done");
        return .{ .@"for" = .{ .@"var" = var_name, .words = words, .body = body } };
    }

    fn parseSelect(self: *Parser) Error!CompoundCommand {
        try self.consume(6, .keyword);
        try self.skipBlanks();
        const start = self.pos;
        while (self.peek()) |c| {
            if (c == '_' or std.ascii.isAlphanumeric(c)) {
                self.pos += 1;
            } else break;
        }
        const var_name = try self.arena.dupe(u8, self.s.items[start..self.pos]);
        try self.mark(start, self.pos, .assignment);
        if (!isName(var_name)) {
            return self.fail("bad select loop variable '{s}'", .{var_name});
        }
        try self.skipSpaceAndNewlines();
        var words: ?[]Word = null;
        if (self.wordAt("in")) {
            try self.consume(2, .keyword);
            var list: std.ArrayList(Word) = .empty;
            while (true) {
                try self.skipBlanks();
                const ch = self.peek() orelse return self.fail("unexpected end of file", .{});
                if (ch == ';') {
                    try self.consume(1, .operator);
                    break;
                } else if (ch == '\n') {
                    self.newline();
                    break;
                } else {
                    const w = try self.parseWord();
                    try self.mark(w.span.start, w.span.end, .argument);
                    try list.append(self.arena, w);
                }
            }
            words = try list.toOwnedSlice(self.arena);
        } else {
            if (self.peek() == ';') self.pos += 1;
        }
        try self.expectReserved("do");
        const body = try self.parseList(&.{"done"}, false);
        try self.expectReserved("done");
        return .{ .select = .{ .@"var" = var_name, .words = words, .body = body } };
    }

    fn parseCase(self: *Parser) Error!CompoundCommand {
        try self.consume(4, .keyword);
        try self.skipBlanks();
        const word = try self.parseWord();
        try self.mark(word.span.start, word.span.end, .argument);
        try self.expectReserved("in");
        var arms: std.ArrayList(CaseArm) = .empty;
        while (true) {
            try self.skipSpaceAndNewlines();
            if (self.wordAt("esac")) {
                try self.consume(4, .keyword);
                break;
            }
            if (self.atEnd()) return self.fail("unexpected end of file (expecting 'esac')", .{});
            if (self.peek() == '(') try self.consume(1, .operator);
            var patterns: std.ArrayList(Word) = .empty;
            while (true) {
                try self.skipBlanks();
                const w = try self.parseWord();
                try self.mark(w.span.start, w.span.end, .argument);
                try patterns.append(self.arena, w);
                try self.skipBlanks();
                const ch = self.peek() orelse return self.unexpected();
                if (ch == '|') {
                    try self.consume(1, .operator);
                } else if (ch == ')') {
                    try self.consume(1, .operator);
                    break;
                } else return self.unexpected();
            }
            const body = try self.parseList(&.{ ";;", "esac" }, true);
            const end_kind: CaseEnd = if (self.startsWith(";;&")) blk: {
                try self.consume(3, .operator);
                break :blk .test_next;
            } else if (self.startsWith(";;")) blk: {
                try self.consume(2, .operator);
                break :blk .@"break";
            } else if (self.startsWith(";&")) blk: {
                try self.consume(2, .operator);
                break :blk .fall_through;
            } else {
                try arms.append(self.arena, .{
                    .patterns = try patterns.toOwnedSlice(self.arena),
                    .body = body,
                    .end = .@"break",
                });
                try self.expectReserved("esac");
                break;
            };
            try arms.append(self.arena, .{
                .patterns = try patterns.toOwnedSlice(self.arena),
                .body = body,
                .end = end_kind,
            });
        }
        return .{ .case = .{
            .word = word,
            .arms = try arms.toOwnedSlice(self.arena),
        } };
    }

    fn parseSimple(self: *Parser) Error!Command {
        const line = self.currentLine();
        var assignments: std.ArrayList(Assignment) = .empty;
        var words: std.ArrayList(Word) = .empty;
        var redirects: std.ArrayList(Redirect) = .empty;
        var decl_assignments: std.ArrayList(Assignment) = .empty;

        while (true) {
            try self.skipBlanks();
            const ch = self.peek() orelse break;
            if (ch == '&' and self.features.ampredir and self.peekAt(1) == '>') {
                // handled below by tryParseRedirect
            } else switch (ch) {
                '\n', ';', '&', '|', ')' => break,
                '(' => {
                    const fname: ?[]const u8 = if (words.items.len == 1 and assignments.items.len == 0 and redirects.items.len == 0)
                        if (words.items[0].asLiteral()) |lit| (if (isName(lit)) lit else null) else null
                    else
                        null;
                    const name = fname orelse return self.unexpected();
                    try self.consume(1, .operator);
                    try self.skipBlanks();
                    if (self.peek() != ')') return self.unexpected();
                    try self.consume(1, .operator);
                    try self.skipSpaceAndNewlines();
                    const body = try self.parseCommand();
                    if (body != .compound) return self.fail("function body must be a compound command", .{});
                    const start = words.items[0].span.start;
                    const source = try self.arena.dupe(u8, self.s.items[start..self.pos]);
                    const fd = try self.arena.create(FunctionDef);
                    fd.* = .{ .name = name, .body = body, .source = source };
                    return .{ .function_def = fd };
                },
                else => {},
            }

            if (try self.tryParseRedirect()) |r| {
                try redirects.append(self.arena, r);
                continue;
            }
            if (self.alias_next_from) |nf| {
                if (self.pos >= nf) {
                    self.alias_next_from = null;
                    if (try self.expandAliasHere()) continue;
                }
            }
            const declaration = if (words.items.len > 0)
                if (words.items[0].asLiteral()) |n|
                    std.mem.eql(u8, n, "local") or
                        std.mem.eql(u8, n, "declare") or
                        std.mem.eql(u8, n, "typeset") or
                        std.mem.eql(u8, n, "readonly") or
                        std.mem.eql(u8, n, "export")
                else
                    false
            else
                false;

            if (words.items.len == 0 or declaration) {
                if (try self.tryParseAssignment()) |res| {
                    if (words.items.len == 0) {
                        try assignments.append(self.arena, res.assignment);
                    } else if (res.assignment.array != null) {
                        const lit_parts = try self.arena.alloc(WordPart, 1);
                        lit_parts[0] = .{ .literal = res.assignment.name };
                        try words.append(self.arena, .{ .parts = lit_parts, .span = res.span });
                        try decl_assignments.append(self.arena, res.assignment);
                    } else {
                        const text = self.s.items[res.span.start..res.span.end];
                        var sub = try self.subParser(text);
                        defer sub.deinit();
                        const w = sub.parseWordUntil(neverStop, true) catch |e| {
                            if (e == error.SyntaxError) return self.propagateDiag(&sub);
                            return e;
                        };
                        const new_parts = try self.arena.alloc(WordPart, w.parts.len);
                        for (w.parts, 0..) |p, idx| {
                            new_parts[idx] = switch (p) {
                                .literal => |s| .{ .quoted = s },
                                .param, .command_subst, .arith => blk: {
                                    const inner = try self.arena.alloc(WordPart, 1);
                                    inner[0] = p;
                                    break :blk .{ .double_quoted = inner };
                                },
                                else => p,
                            };
                        }
                        try words.append(self.arena, .{ .parts = new_parts, .span = res.span });
                    }
                    continue;
                }
            }

            const w = try self.parseWord();
            if (words.items.len == 0) {
                if (try splitAssignment(self.arena, w)) |a| {
                    const name_end = w.span.start + a.name.len + 1;
                    try self.mark(w.span.start, name_end, .assignment);
                    try assignments.append(self.arena, a);
                    continue;
                }
            }
            const kind: TokenKind = if (words.items.len == 0) .command else .argument;
            try self.mark(w.span.start, w.span.end, kind);
            try words.append(self.arena, w);
        }

        if (words.items.len == 0 and assignments.items.len == 0 and redirects.items.len == 0) {
            return self.unexpected();
        }
        return .{ .simple = .{
            .assignments = try assignments.toOwnedSlice(self.arena),
            .words = try words.toOwnedSlice(self.arena),
            .redirects = try redirects.toOwnedSlice(self.arena),
            .decl_assignments = try decl_assignments.toOwnedSlice(self.arena),
            .line = line,
        } };
    }

    // ---- arithmetic / cond / assignments ----

    fn tryReadArithText(self: *Parser) Error!?[]u8 {
        const begin = self.pos;
        var depth: usize = 0;
        while (true) {
            const c = self.peek() orelse return self.fail("unterminated arithmetic expression", .{});
            switch (c) {
                '\\' => {
                    self.pos += 1;
                    if (self.peek() != null) self.pos += 1;
                    continue;
                },
                '\'' => {
                    self.pos += 1;
                    while (self.peek()) |x| {
                        if (x == '\'') {
                            self.pos += 1;
                            break;
                        }
                        self.pos += 1;
                    }
                    continue;
                },
                '"' => {
                    self.pos += 1;
                    while (self.peek()) |x| {
                        if (x == '\\') {
                            self.pos = @min(self.pos + 2, self.s.items.len);
                        } else if (x == '"') {
                            self.pos += 1;
                            break;
                        } else {
                            self.pos += 1;
                        }
                    }
                    continue;
                },
                '(' => depth += 1,
                ')' => {
                    if (depth == 0) {
                        if (self.peekAt(1) == ')') break;
                        return null;
                    }
                    depth -= 1;
                },
                else => {},
            }
            self.pos += 1;
        }
        const text = try self.gpa.dupe(u8, self.s.items[begin..self.pos]);
        try self.mark(begin -| 2, self.pos + 2, .substitution);
        self.pos += 2;
        return text;
    }

    fn readArithText(self: *Parser) Error![]u8 {
        return (try self.tryReadArithText()) orelse self.fail("unterminated arithmetic expression", .{});
    }

    fn arithWord(self: *Parser, text: []const u8) Error!Word {
        var sub = try self.subParser(text);
        defer sub.deinit();
        const parts = sub.parseDqParts(true) catch |e| {
            if (e == error.SyntaxError) return self.propagateDiag(&sub);
            return e;
        };
        return .{ .parts = parts };
    }

    fn subscriptWord(self: *Parser, text: []const u8) Error!Word {
        var sub = try self.subParser(text);
        defer sub.deinit();
        const w = sub.parseWordUntil(neverStop, true) catch |e| {
            if (e == error.SyntaxError) return self.propagateDiag(&sub);
            return e;
        };
        return .{ .parts = w.parts };
    }

    fn parseArithFor(self: *Parser) Error!CompoundCommand {
        self.pos += 2;
        const text = try self.readArithText();
        defer self.gpa.free(text);

        var parts: [3][]const u8 = undefined;
        var count: usize = 0;
        var depth: i32 = 0;
        var seg_start: usize = 0;
        for (text, 0..) |c, idx| {
            switch (c) {
                '(' => depth += 1,
                ')' => depth -= 1,
                ';' => {
                    if (depth == 0) {
                        if (count >= 2) return self.fail("for ((: expected three expressions separated by ';'", .{});
                        parts[count] = text[seg_start..idx];
                        count += 1;
                        seg_start = idx + 1;
                    }
                },
                else => {},
            }
        }
        if (count != 2) return self.fail("for ((: expected three expressions separated by ';'", .{});
        parts[2] = text[seg_start..];

        try self.skipBlanks();
        if (self.peek() == ';') try self.consume(1, .operator);
        try self.expectReserved("do");
        const body = try self.parseList(&.{"done"}, false);
        try self.expectReserved("done");
        return .{ .arith_for = .{
            .init = try self.arithWord(parts[0]),
            .cond = try self.arithWord(parts[1]),
            .step = try self.arithWord(parts[2]),
            .body = body,
        } };
    }

    fn skipCondBlanks(self: *Parser) void {
        while (true) {
            const c = self.peek() orelse return;
            if (c == ' ' or c == '\t') {
                self.pos += 1;
            } else if (c == '\\' and self.peekAt(1) == '\n') {
                self.pos += 2;
            } else return;
        }
    }

    fn skipCondSpace(self: *Parser) void {
        while (true) {
            self.skipCondBlanks();
            if (self.peek() == '\n') {
                self.newline();
            } else return;
        }
    }

    fn parseCond(self: *Parser) Error!CompoundCommand {
        try self.consume(2, .keyword);
        const saved = self.features.extglob;
        self.features.extglob = true;
        const expr = self.condOr() catch |e| {
            self.features.extglob = saved;
            return e;
        };
        self.features.extglob = saved;
        self.skipCondSpace();
        if (!self.wordAt("]]")) return self.fail("expected ']]'", .{});
        try self.consume(2, .keyword);
        return .{ .cond = expr };
    }

    fn condOr(self: *Parser) Error!*CondExpr {
        var l = try self.condAnd();
        while (true) {
            self.skipCondSpace();
            if (!self.startsWith("||")) return l;
            try self.consume(2, .operator);
            const r = try self.condAnd();
            const node = try self.arena.create(CondExpr);
            node.* = .{ .@"or" = .{ .lhs = l, .rhs = r } };
            l = node;
        }
    }

    fn condAnd(self: *Parser) Error!*CondExpr {
        var l = try self.condNot();
        while (true) {
            self.skipCondSpace();
            if (!self.startsWith("&&")) return l;
            try self.consume(2, .operator);
            const r = try self.condNot();
            const node = try self.arena.create(CondExpr);
            node.* = .{ .@"and" = .{ .lhs = l, .rhs = r } };
            l = node;
        }
    }

    const cond_binary_ops = [_][]const u8{
        "==", "!=", "=~", "=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef",
    };

    const cond_unary_ops = [_][]const u8{
        "-a", "-b", "-c", "-d", "-e", "-f", "-g", "-h", "-k", "-p", "-r", "-s", "-t", "-u", "-w", "-x", "-G", "-L",
        "-N", "-O", "-S", "-z", "-n", "-v", "-o",
    };

    fn atCondBinaryOp(self: *const Parser) bool {
        if (self.startsWith("<") or self.startsWith(">")) return true;
        for (cond_binary_ops) |op| {
            if (self.wordAt(op)) return true;
        }
        return false;
    }

    fn condNot(self: *Parser) Error!*CondExpr {
        self.skipCondSpace();
        if (self.wordAt("!")) {
            const save = self.pos;
            const tok_len = if (self.tokens) |t| t.items.len else 0;
            try self.consume(1, .operator);
            self.skipCondSpace();
            if (!self.atCondBinaryOp() and !self.wordAt("]]") and !self.startsWith("&&") and !self.startsWith("||") and self.peek() != ')') {
                const inner = try self.condNot();
                const node = try self.arena.create(CondExpr);
                node.* = .{ .not = inner };
                return node;
            }
            self.pos = save;
            if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
        }
        return self.condPrimary();
    }

    fn condWord(self: *Parser) Error!Word {
        self.skipCondSpace();
        if (self.atEnd() or self.wordAt("]]") or self.startsWith("&&") or self.startsWith("||")) {
            return self.unexpected();
        }
        const w = try self.parseWord();
        try self.mark(w.span.start, w.span.end, .argument);
        return w;
    }

    fn condRegexWord(self: *Parser) Error!Word {
        self.skipCondSpace();
        const start = self.pos;
        var depth: usize = 0;
        var brace_depth: usize = 0;
        var in_bracket = false;
        var bracket_start: usize = 0;
        while (self.peek()) |c| {
            if (in_bracket) {
                if (c == '\\') {
                    self.pos = @min(self.pos + 2, self.s.items.len);
                    continue;
                } else if (c == '[' and (self.peekAt(1) == ':' or self.peekAt(1) == '.' or self.peekAt(1) == '=')) {
                    const delim = self.peekAt(1).?;
                    self.pos += 2;
                    while (self.peek()) |x| {
                        if (x == delim and self.peekAt(1) == ']') {
                            self.pos += 2;
                            break;
                        }
                        self.pos += 1;
                    }
                    continue;
                } else if (c == ']' and self.pos > bracket_start and
                    !(self.pos == bracket_start + 1 and (self.s.items[bracket_start] == '^' or self.s.items[bracket_start] == '!')))
                {
                    in_bracket = false;
                }
                self.pos += 1;
                continue;
            }
            switch (c) {
                ' ', '\t', '\n' => if (depth == 0 and brace_depth == 0) break,
                '(' => depth += 1,
                ')' => {
                    if (depth == 0 and brace_depth == 0) break;
                    if (depth > 0) depth -= 1;
                },
                '[' => {
                    in_bracket = true;
                    bracket_start = self.pos + 1;
                },
                '$' => {
                    if (self.peekAt(1) == '{') {
                        brace_depth += 1;
                        self.pos += 2;
                        continue;
                    }
                },
                '}' => if (brace_depth > 0) {
                    brace_depth -= 1;
                },
                '\\' => self.pos += 1,
                '\'', '"' => {
                    self.pos += 1;
                    while (self.peek()) |x| {
                        if (x == c) break;
                        if (c == '"' and x == '\\') self.pos += 1;
                        self.pos += 1;
                    }
                },
                else => {},
            }
            self.pos += 1;
        }
        const end = @min(self.pos, self.s.items.len);
        self.pos = end;
        const text = self.s.items[start..end];
        if (text.len == 0) return self.unexpected();
        try self.mark(start, end, .string);
        var sub = try self.subParser(text);
        defer sub.deinit();
        const w = sub.parseWordUntil(neverStop, true) catch |e| {
            if (e == error.SyntaxError) return self.propagateDiag(&sub);
            return e;
        };
        return .{ .parts = w.parts, .span = .{ .start = start, .end = end } };
    }

    fn condPrimary(self: *Parser) Error!*CondExpr {
        self.skipCondSpace();
        if (self.peek() == '(') {
            try self.consume(1, .operator);
            const e = try self.condOr();
            self.skipCondSpace();
            if (self.peek() != ')') return self.fail("expected ')'", .{});
            try self.consume(1, .operator);
            return e;
        }
        for (cond_unary_ops) |op| {
            if (self.wordAt(op)) {
                const save = self.pos;
                const tok_len = if (self.tokens) |t| t.items.len else 0;
                try self.consume(2, .operator);
                self.skipCondSpace();
                if (!(self.atCondBinaryOp() or self.wordAt("]]") or self.startsWith("&&") or self.startsWith("||") or self.peek() == ')')) {
                    const w = try self.condWord();
                    const node = try self.arena.create(CondExpr);
                    node.* = .{ .unary = .{ .op = op, .word = w } };
                    return node;
                }
                self.pos = save;
                if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
                break;
            }
        }
        const left = try self.condWord();
        self.skipCondBlanks();
        if (self.startsWith("<") or self.startsWith(">")) {
            const op: []const u8 = if (self.peek() == '<') "<" else ">";
            try self.consume(1, .operator);
            const right = try self.condWord();
            const node = try self.arena.create(CondExpr);
            node.* = .{ .binary = .{ .lhs = left, .op = op, .rhs = right } };
            return node;
        }
        for (cond_binary_ops) |op| {
            if (self.wordAt(op)) {
                try self.consume(op.len, .operator);
                const right = if (std.mem.eql(u8, op, "=~")) try self.condRegexWord() else try self.condWord();
                const node = try self.arena.create(CondExpr);
                node.* = .{ .binary = .{ .lhs = left, .op = op, .rhs = right } };
                return node;
            }
        }
        const node = try self.arena.create(CondExpr);
        node.* = .{ .word = left };
        return node;
    }

    fn scanBracketEnd(self: *const Parser, open: usize, stop_at_newline: bool) ?usize {
        var p = open;
        var depth: usize = 0;
        while (p < self.s.items.len) {
            const c = self.s.items[p];
            if (stop_at_newline and c == '\n') return null;
            switch (c) {
                '\\' => {
                    p += 2;
                    continue;
                },
                '\'' => {
                    p += 1;
                    while (p < self.s.items.len and self.s.items[p] != '\'') : (p += 1) {}
                    if (p >= self.s.items.len) return null;
                },
                '"' => {
                    p += 1;
                    while (p < self.s.items.len) {
                        if (self.s.items[p] == '\\') {
                            p += 2;
                            continue;
                        }
                        if (self.s.items[p] == '"') break;
                        p += 1;
                    }
                    if (p >= self.s.items.len) return null;
                },
                '[' => depth += 1,
                ']' => {
                    depth -= 1;
                    if (depth == 0) return p;
                },
                else => {},
            }
            p += 1;
        }
        return null;
    }

    const ParsedAssignment = struct {
        assignment: Assignment,
        span: Span,
    };

    fn tryParseAssignment(self: *Parser) Error!?ParsedAssignment {
        if (!self.features.arrays) return null;
        const start = self.pos;
        var p = self.pos;
        while (p < self.s.items.len and (self.s.items[p] == '_' or std.ascii.isAlphanumeric(self.s.items[p]))) : (p += 1) {}
        const name_slice = self.s.items[start..p];
        if (!isName(name_slice)) return null;

        var index_slice: ?[]const u8 = null;
        if (p < self.s.items.len and self.s.items[p] == '[') {
            const open = p;
            const close = self.scanBracketEnd(open, true) orelse return null;
            index_slice = self.s.items[open + 1 .. close];
            p = close + 1;
        }
        var append = false;
        if (p < self.s.items.len and self.s.items[p] == '+') {
            append = true;
            p += 1;
        }
        if (p >= self.s.items.len or self.s.items[p] != '=') return null;

        const name = try self.arena.dupe(u8, name_slice);
        const idx_copy: ?[]u8 = if (index_slice) |is| try self.gpa.dupe(u8, is) else null;
        defer if (idx_copy) |ic| self.gpa.free(ic);

        try self.mark(start, p + 1, .assignment);
        self.pos = p + 1;

        const index: ?Word = if (idx_copy) |ic| try self.subscriptWord(ic) else null;
        if (self.peek() == '(' and index == null) {
            try self.consume(1, .operator);
            var items: std.ArrayList(Word) = .empty;
            while (true) {
                try self.skipSpaceAndNewlines();
                const ch = self.peek() orelse return self.fail("unterminated array assignment", .{});
                if (ch == ')') {
                    try self.consume(1, .operator);
                    break;
                }
                const w = try self.parseWord();
                try self.mark(w.span.start, w.span.end, .argument);
                try items.append(self.arena, w);
            }
            return .{
                .assignment = .{
                    .name = name,
                    .array = try items.toOwnedSlice(self.arena),
                    .append = append,
                },
                .span = .{ .start = start, .end = self.pos },
            };
        }
        const value = try self.parseWordUntil(isWordStop, true);
        return .{
            .assignment = .{
                .name = name,
                .value = value,
                .index = index,
                .append = append,
            },
            .span = .{ .start = start, .end = self.pos },
        };
    }

    // ---- redirects & heredocs ----

    fn tryParseRedirect(self: *Parser) Error!?Redirect {
        const save = self.pos;
        var fd_var: ?[]const u8 = null;
        if (self.peek() == '{') {
            var q = self.pos + 1;
            while (q < self.s.items.len) : (q += 1) {
                const c = self.s.items[q];
                if (c == '_' or std.ascii.isAlphanumeric(c)) continue;
                break;
            }
            if (q > self.pos + 1 and q < self.s.items.len and self.s.items[q] == '}' and
                q + 1 < self.s.items.len and (self.s.items[q + 1] == '<' or self.s.items[q + 1] == '>'))
            {
                fd_var = try self.arena.dupe(u8, self.s.items[self.pos + 1 .. q]);
                self.pos = q + 1;
            }
        }
        var p = self.pos;
        while (p < self.s.items.len and std.ascii.isDigit(self.s.items[p])) : (p += 1) {}
        var fd: ?i32 = null;
        if (p > self.pos and p < self.s.items.len and (self.s.items[p] == '<' or self.s.items[p] == '>')) {
            fd = std.fmt.parseInt(i32, self.s.items[self.pos..p], 10) catch {
                return self.failAt(self.pos, false, "file descriptor number too large", .{});
            };
            self.pos = p;
        }
        if (self.features.procsubst and (self.startsWith("<(") or self.startsWith(">("))) {
            self.pos = save;
            return null;
        }
        if (self.features.ampredir and fd == null and self.startsWith("&>")) {
            const is_append = self.startsWith("&>>");
            self.pos += if (is_append) 3 else 2;
            try self.mark(save, self.pos, .redirect);
            try self.skipBlanks();
            const target = try self.parseWord();
            try self.mark(target.span.start, target.span.end, .argument);
            return .{ .fd = null, .fd_var = fd_var, .op = if (is_append) .append_both else .output_both, .target = target };
        }
        if (self.features.herestring and self.startsWith("<<<")) {
            self.pos += 3;
            try self.mark(save, self.pos, .redirect);
            try self.skipBlanks();
            const target = try self.parseWord();
            try self.mark(target.span.start, target.span.end, .string);
            return .{ .fd = fd, .fd_var = fd_var, .op = .here_string, .target = target };
        }

        const OpSpec = struct { text: []const u8, op: RedirOp };
        const ops = [_]OpSpec{
            .{ .text = "<<-", .op = .here_doc },
            .{ .text = "<<", .op = .here_doc },
            .{ .text = "<&", .op = .dup_input },
            .{ .text = "<>", .op = .read_write },
            .{ .text = "<", .op = .input },
            .{ .text = ">>", .op = .append },
            .{ .text = ">&", .op = .dup_output },
            .{ .text = ">|", .op = .clobber },
            .{ .text = ">", .op = .output },
        };
        var matched: ?OpSpec = null;
        for (ops) |spec| {
            if (self.startsWith(spec.text)) {
                matched = spec;
                break;
            }
        }
        const spec = matched orelse {
            self.pos = save;
            return null;
        };
        self.pos += spec.text.len;
        try self.mark(save, self.pos, .redirect);
        try self.skipBlanks();
        const word = try self.parseWord();
        const kind: TokenKind = if (spec.op == .here_doc) .string else .argument;
        try self.mark(word.span.start, word.span.end, kind);
        const target = if (spec.op == .here_doc) blk: {
            const delim = try heredocDelimiterRaw(self.gpa, self.s.items[word.span.start..word.span.end]);
            defer self.gpa.free(delim.text);
            break :blk try self.readHeredoc(delim.text, std.mem.eql(u8, spec.text, "<<-"), delim.quoted);
        } else word;
        return .{ .fd = fd, .fd_var = fd_var, .op = spec.op, .target = target };
    }

    fn readHeredoc(self: *Parser, delim: []const u8, strip_tabs: bool, quoted: bool) Error!Word {
        const jump: HeredocJump = self.heredoc_jump orelse blk: {
            var i = self.pos;
            while (true) {
                if (i >= self.s.items.len) {
                    return self.failAt(self.s.items.len, true, "here-document not terminated by '{s}'", .{delim});
                }
                if (self.s.items[i] == '\\' and i + 1 < self.s.items.len and self.s.items[i + 1] == '\n') {
                    i += 2;
                    continue;
                }
                if (self.s.items[i] == '\n') break :blk .{ .nl = i, .@"resume" = i + 1 };
                i += 1;
            }
        };
        var p = jump.@"resume";
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);

        while (true) {
            if (p >= self.s.items.len) {
                return self.failAt(self.s.items.len, true, "here-document not terminated by '{s}'", .{delim});
            }
            var end = p;
            while (end < self.s.items.len and self.s.items[end] != '\n') : (end += 1) {}
            var line = self.s.items[p..end];
            if (strip_tabs) {
                while (line.len > 0 and line[0] == '\t') line = line[1..];
            }
            if (std.mem.eql(u8, line, delim)) {
                p = @min(end + 1, self.s.items.len);
                break;
            }
            if (end >= self.s.items.len) {
                return self.failAt(self.s.items.len, true, "here-document not terminated by '{s}'", .{delim});
            }
            try body.appendSlice(self.gpa, line);
            try body.append(self.gpa, '\n');
            p = end + 1;
        }
        self.heredoc_jump = .{ .nl = jump.nl, .@"resume" = p };

        const parts = try self.arena.alloc(WordPart, 1);
        if (quoted) {
            parts[0] = .{ .quoted = try self.arena.dupe(u8, body.items) };
        } else {
            var sub = try self.subParser(body.items);
            defer sub.deinit();
            const dq = sub.parseDqParts(true) catch |e| {
                if (e == error.SyntaxError) return self.propagateDiag(&sub);
                return e;
            };
            parts[0] = .{ .double_quoted = dq };
        }
        return .{ .parts = parts };
    }

    // ---- words, quotes, expansions ----

    fn isWordStop(c: u8) bool {
        return switch (c) {
            ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => true,
            else => false,
        };
    }

    fn neverStop(_: u8) bool {
        return false;
    }

    fn stopColonOrBrace(c: u8) bool {
        return c == ':' or c == '}';
    }

    fn stopSlashOrBrace(c: u8) bool {
        return c == '/' or c == '}';
    }

    fn stopBrace(c: u8) bool {
        return c == '}';
    }

    fn parseWord(self: *Parser) Error!Word {
        return self.parseWordUntil(isWordStop, false);
    }

    fn flushLiteral(self: *Parser, lit: *std.ArrayList(u8), parts: *std.ArrayList(WordPart)) !void {
        if (lit.items.len > 0) {
            try parts.append(self.arena, .{ .literal = try self.arena.dupe(u8, lit.items) });
            lit.clearRetainingCapacity();
        }
    }

    fn parseWordUntil(self: *Parser, stop: *const fn (u8) bool, allow_empty: bool) Error!Word {
        const start = self.pos;
        var parts: std.ArrayList(WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        defer lit.deinit(self.gpa);

        var xdepth: usize = 0;
        var in_bracket = false;
        var bracket_start: usize = 0;

        while (self.peek()) |c| {
            if (self.features.procsubst and (c == '<' or c == '>') and self.peekAt(1) == '(') {
                try self.flushLiteral(&lit, &parts);
                const open = self.pos;
                self.pos += 2;
                const prog = try self.parseList(&.{")"}, true);
                self.pos += 1;
                try self.mark(open, open + 2, .substitution);
                try self.mark(self.pos - 1, self.pos, .substitution);
                try parts.append(self.arena, .{ .proc_subst = .{ .output = c == '>', .prog = prog } });
                continue;
            }
            if (xdepth > 0 and in_bracket) {
                if (c == '\n') return self.fail("unterminated extended pattern", .{});
                if (c == '[' and (self.peekAt(1) == ':' or self.peekAt(1) == '.' or self.peekAt(1) == '=')) {
                    const delim = self.peekAt(1).?;
                    try lit.append(self.gpa, '[');
                    try lit.append(self.gpa, delim);
                    self.pos += 2;
                    while (self.peek()) |x| {
                        try lit.append(self.gpa, x);
                        self.pos += 1;
                        if (x == delim and self.peek() == ']') {
                            try lit.append(self.gpa, ']');
                            self.pos += 1;
                            break;
                        }
                    }
                    continue;
                }
                if (c == ']' and self.pos > bracket_start and
                    !(self.pos == bracket_start + 1 and (self.s.items[bracket_start] == '!' or self.s.items[bracket_start] == '^')))
                {
                    in_bracket = false;
                    try lit.append(self.gpa, c);
                    self.pos += 1;
                    continue;
                }
                switch (c) {
                    '(', ')', '|', ' ', '\t', '<', '>', ';', '&' => {
                        try lit.append(self.gpa, c);
                        self.pos += 1;
                        continue;
                    },
                    else => {},
                }
            }
            if (self.features.extglob and (c == '?' or c == '*' or c == '+' or c == '@' or c == '!') and self.peekAt(1) == '(') {
                try lit.append(self.gpa, c);
                try lit.append(self.gpa, '(');
                self.pos += 2;
                xdepth += 1;
                continue;
            }
            if (xdepth > 0) {
                switch (c) {
                    '[' => {
                        in_bracket = true;
                        bracket_start = self.pos + 1;
                        try lit.append(self.gpa, c);
                        self.pos += 1;
                        continue;
                    },
                    '(', ')', '|', ' ', '\t', '<', '>', ';', '&' => {
                        if (c == '(') xdepth += 1 else if (c == ')') xdepth -= 1;
                        try lit.append(self.gpa, c);
                        self.pos += 1;
                        continue;
                    },
                    '\n' => return self.fail("unterminated extended pattern", .{}),
                    else => {},
                }
            } else if (stop(c)) {
                break;
            }

            switch (c) {
                '\\' => {
                    if (self.peekAt(1)) |n| {
                        if (n == '\n') {
                            self.pos += 2;
                        } else {
                            try self.flushLiteral(&lit, &parts);
                            const q = try self.arena.dupe(u8, &.{n});
                            try parts.append(self.arena, .{ .quoted = q });
                            try self.consume(2, .string);
                        }
                    } else {
                        try lit.append(self.gpa, '\\');
                        self.pos += 1;
                    }
                },
                '\'' => {
                    if (!self.in_dquote) {
                        try self.flushLiteral(&lit, &parts);
                        const open = self.pos;
                        self.pos += 1;
                        const begin = self.pos;
                        while (self.peek()) |ch| {
                            if (ch == '\'') break;
                            self.pos += 1;
                        }
                        if (self.atEnd()) {
                            try self.mark(open, self.pos, .string);
                            return self.fail("unterminated single quote", .{});
                        }
                        try parts.append(self.arena, .{ .quoted = try self.arena.dupe(u8, self.s.items[begin..self.pos]) });
                        self.pos += 1;
                        try self.mark(open, self.pos, .string);
                    } else {
                        try lit.append(self.gpa, c);
                        self.pos += 1;
                    }
                },
                '"' => {
                    try self.flushLiteral(&lit, &parts);
                    const open = self.pos;
                    self.pos += 1;
                    const inner = self.parseDqParts(false) catch |e| {
                        try self.mark(open, self.pos, .string);
                        return e;
                    };
                    try self.mark(open, self.pos, .string);
                    try parts.append(self.arena, .{ .double_quoted = inner });
                },
                '$' => {
                    if (self.peekAt(1) == '\'') {
                        try self.flushLiteral(&lit, &parts);
                        const open = self.pos;
                        self.pos += 2;
                        var raw: std.ArrayList(u8) = .empty;
                        defer raw.deinit(self.gpa);
                        while (true) {
                            const ch = self.peek() orelse {
                                try self.mark(open, self.pos, .string);
                                return self.fail("unterminated $' quote", .{});
                            };
                            if (ch == '\'') break;
                            if (ch == '\\') {
                                try raw.append(self.gpa, '\\');
                                if (self.peekAt(1)) |n| {
                                    try raw.append(self.gpa, n);
                                    self.pos += 2;
                                } else {
                                    self.pos += 1;
                                }
                            } else {
                                try raw.append(self.gpa, ch);
                                self.pos += 1;
                            }
                        }
                        self.pos += 1;
                        try self.mark(open, self.pos, .string);
                        const decoded = try ansiCUnescape(self.arena, raw.items);
                        try parts.append(self.arena, .{ .quoted = decoded });
                    } else if (try self.parseDollar()) |p| {
                        try self.flushLiteral(&lit, &parts);
                        try parts.append(self.arena, p);
                    } else {
                        try lit.append(self.gpa, '$');
                        self.pos += 1;
                    }
                },
                '`' => {
                    try self.flushLiteral(&lit, &parts);
                    try parts.append(self.arena, try self.parseBacktick());
                },
                else => {
                    try lit.append(self.gpa, c);
                    self.pos += 1;
                },
            }
        }
        if (xdepth > 0) return self.fail("unterminated extended pattern", .{});
        try self.flushLiteral(&lit, &parts);
        if (self.pos == start and !allow_empty) return self.unexpected();
        return .{
            .parts = try parts.toOwnedSlice(self.arena),
            .span = .{ .start = start, .end = self.pos },
        };
    }

    fn parseDqParts(self: *Parser, heredoc: bool) Error![]WordPart {
        const saved = self.in_dquote;
        if (!heredoc) self.in_dquote = true;
        const res = self.parseDqPartsInner(heredoc);
        self.in_dquote = saved;
        return res;
    }

    fn parseDqPartsInner(self: *Parser, heredoc: bool) Error![]WordPart {
        var parts: std.ArrayList(WordPart) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        defer lit.deinit(self.gpa);

        while (true) {
            const c = self.peek() orelse {
                if (heredoc) break;
                return self.fail("unterminated double quote", .{});
            };
            if (c == '"' and !heredoc) {
                self.pos += 1;
                break;
            }
            switch (c) {
                '\\' => {
                    if (self.peekAt(1)) |n| {
                        if (n == '\n') {
                            self.pos += 2;
                        } else if (n == '$' or n == '`' or n == '\\' or (n == '"' and !heredoc)) {
                            try lit.append(self.gpa, n);
                            self.pos += 2;
                        } else {
                            try lit.append(self.gpa, '\\');
                            self.pos += 1;
                        }
                    } else {
                        try lit.append(self.gpa, '\\');
                        self.pos += 1;
                    }
                },
                '$' => {
                    if (try self.parseDollar()) |p| {
                        try self.flushLiteral(&lit, &parts);
                        try parts.append(self.arena, p);
                    } else {
                        try lit.append(self.gpa, '$');
                        self.pos += 1;
                    }
                },
                '`' => {
                    try self.flushLiteral(&lit, &parts);
                    try parts.append(self.arena, try self.parseBacktick());
                },
                else => {
                    try lit.append(self.gpa, c);
                    self.pos += 1;
                },
            }
        }
        try self.flushLiteral(&lit, &parts);
        return try parts.toOwnedSlice(self.arena);
    }

    fn parseDollar(self: *Parser) Error!?WordPart {
        const start = self.pos;
        const res = self.parseDollarInner();
        if (res) |opt_part| {
            if (opt_part) |p| {
                switch (p) {
                    .param => try self.mark(start, self.pos, .variable),
                    .arith => try self.mark(start, self.pos, .substitution),
                    else => {
                        if (start + 1 < self.s.items.len and self.s.items[start + 1] == '(') {
                            try self.mark(start, start + 2, .substitution);
                            try self.mark(self.pos - 1, self.pos, .substitution);
                        }
                    },
                }
            }
            return opt_part;
        } else |e| {
            if (start + 1 < self.s.items.len and self.s.items[start + 1] == '(') {
                try self.mark(start, start + 2, .substitution);
            } else {
                try self.mark(start, self.pos, .variable);
            }
            return e;
        }
    }

    fn parseDollarInner(self: *Parser) Error!?WordPart {
        const next = self.peekAt(1) orelse return null;
        if (next == '(' and self.peekAt(2) == '(') {
            const save = self.pos;
            const tok_len = if (self.tokens) |t| t.items.len else 0;
            self.pos += 3;
            const begin = self.pos;
            if (try self.tryReadArithText()) |text| {
                defer self.gpa.free(text);
                var sub = try self.subParser(text);
                defer sub.deinit();
                const parts = sub.parseDqParts(true) catch |e| {
                    if (e == error.SyntaxError) return self.propagateDiag(&sub);
                    return e;
                };
                return .{ .arith = .{ .parts = parts, .span = .{ .start = begin, .end = self.pos } } };
            }
            self.pos = save;
            if (self.tokens) |*t| t.shrinkRetainingCapacity(tok_len);
            self.pos += 2;
            const saved_dq = self.in_dquote;
            self.in_dquote = false;
            const prog = self.parseList(&.{")"}, true) catch |e| {
                self.in_dquote = saved_dq;
                return e;
            };
            self.in_dquote = saved_dq;
            self.pos += 1;
            return .{ .command_subst = prog };
        }
        if (next == '(') {
            self.pos += 2;
            const saved_dq = self.in_dquote;
            self.in_dquote = false;
            const prog = self.parseList(&.{")"}, true) catch |e| {
                self.in_dquote = saved_dq;
                return e;
            };
            self.in_dquote = saved_dq;
            self.pos += 1;
            return .{ .command_subst = prog };
        }
        if (next == '{') {
            self.pos += 2;
            return try self.parseBracedParam();
        }
        if (next == '_' or std.ascii.isAlphabetic(next)) {
            self.pos += 1;
            const begin = self.pos;
            while (self.peek()) |c| {
                if (c == '_' or std.ascii.isAlphanumeric(c)) {
                    self.pos += 1;
                } else break;
            }
            const prm = try self.arena.create(Param);
            prm.* = Param.plain(try self.arena.dupe(u8, self.s.items[begin..self.pos]));
            return .{ .param = prm };
        }
        if (std.ascii.isDigit(next) or std.mem.indexOfScalar(u8, "@*#?-$!", next) != null) {
            self.pos += 2;
            const prm = try self.arena.create(Param);
            prm.* = Param.plain(try self.arena.dupe(u8, &.{next}));
            return .{ .param = prm };
        }
        return null;
    }

    fn readParamName(self: *Parser) ![]const u8 {
        const begin = self.pos;
        if (self.peek()) |c| {
            if (c == '_' or std.ascii.isAlphabetic(c)) {
                while (self.peek()) |ch| {
                    if (ch == '_' or std.ascii.isAlphanumeric(ch)) self.pos += 1 else break;
                }
            } else if (std.ascii.isDigit(c)) {
                while (self.peek()) |ch| {
                    if (std.ascii.isDigit(ch)) self.pos += 1 else break;
                }
            } else if (std.mem.indexOfScalar(u8, "@*#?-$!", c) != null) {
                self.pos += 1;
            }
        }
        return try self.arena.dupe(u8, self.s.items[begin..self.pos]);
    }

    fn parseSubscript(self: *Parser) Error!Word {
        const open = self.pos;
        const close = self.scanBracketEnd(open, false) orelse return self.fail("unterminated subscript", .{});
        const text = try self.gpa.dupe(u8, self.s.items[open + 1 .. close]);
        defer self.gpa.free(text);
        self.pos = close + 1;
        if (std.mem.eql(u8, text, "@") or std.mem.eql(u8, text, "*")) {
            const parts = try self.arena.alloc(WordPart, 1);
            parts[0] = .{ .literal = try self.arena.dupe(u8, text) };
            return .{ .parts = parts };
        }
        return self.subscriptWord(text);
    }

    fn makeParam(self: *Parser, name: []const u8, op: ParamOp, index: ?Word, indirect: bool, all_keys: bool) !WordPart {
        const prm = try self.arena.create(Param);
        if (all_keys) {
            prm.* = .{ .name = name, .op = .keys, .index = index, .indirect = false };
        } else {
            prm.* = .{ .name = name, .op = op, .index = index, .indirect = indirect };
        }
        return .{ .param = prm };
    }

    fn parseBracedParam(self: *Parser) Error!WordPart {
        const content_start = self.pos;
        const bash = self.features.arrays or self.features.subst;
        // ${#name} is length; ${#} is positional count.
        if (self.peek() == '#' and self.peekAt(1) != '}' and self.peekAt(1) != null) {
            const save = self.pos;
            self.pos += 1;
            const name = try self.readParamName();
            const index: ?Word = if (self.features.arrays and name.len > 0 and self.peek() == '[')
                try self.parseSubscript()
            else
                null;
            if (name.len > 0 and self.peek() == '}') {
                self.pos += 1;
                const prm = try self.arena.create(Param);
                prm.* = .{ .name = name, .op = .length, .index = index, .indirect = false };
                return .{ .param = prm };
            }
            self.pos = save;
        }
        var indirect = false;
        if (bash and self.peek() == '!' and self.peekAt(1) != '}' and self.peekAt(1) != null) {
            self.pos += 1;
            indirect = true;
        }
        const name = try self.readParamName();
        if (name.len == 0) return self.invalidParam(content_start);
        const index: ?Word = if (self.features.arrays and self.peek() == '[')
            try self.parseSubscript()
        else
            null;
        const all_keys = indirect and if (index) |idx|
            if (idx.asLiteral()) |t| (std.mem.eql(u8, t, "@") or std.mem.eql(u8, t, "*")) else false
        else
            false;

        if (self.features.subst) {
            if (self.peek()) |ch| {
                if (ch == ':') {
                    const nxt = self.peekAt(1);
                    if (nxt != '-' and nxt != '=' and nxt != '?' and nxt != '+') {
                        self.pos += 1;
                        const offset = try self.parseWordUntil(stopColonOrBrace, true);
                        var length: ?Word = null;
                        if (self.peek() == ':') {
                            self.pos += 1;
                            length = try self.parseWordUntil(stopBrace, true);
                        }
                        if (self.peek() != '}') return self.fail("unterminated parameter expansion", .{});
                        self.pos += 1;
                        return self.makeParam(name, .{ .substring = .{ .offset = offset, .length = length } }, index, indirect, all_keys);
                    }
                } else if (ch == '/') {
                    self.pos += 1;
                    const mode: ReplaceMode = switch (self.peek() orelse 0) {
                        '/' => .all,
                        '#' => .prefix,
                        '%' => .suffix,
                        else => .first,
                    };
                    if (mode != .first) self.pos += 1;
                    const pattern = try self.parseWordUntil(stopSlashOrBrace, true);
                    var with: Word = .{};
                    if (self.peek() == '/') {
                        self.pos += 1;
                        with = try self.parseWordUntil(stopBrace, true);
                    }
                    if (self.peek() != '}') return self.fail("unterminated parameter expansion", .{});
                    self.pos += 1;
                    return self.makeParam(name, .{ .replace = .{ .mode = mode, .pattern = pattern, .with = with } }, index, indirect, all_keys);
                } else if (ch == '^' or ch == ',') {
                    self.pos += 1;
                    const all = self.peek() == ch;
                    if (all) self.pos += 1;
                    if (self.peek() != '}') return self.invalidParam(content_start);
                    self.pos += 1;
                    return self.makeParam(name, .{ .case_conv = .{ .upper = ch == '^', .all = all } }, index, indirect, all_keys);
                } else if (ch == '@') {
                    self.pos += 1;
                    const op_ch = self.peek() orelse return self.invalidParam(content_start);
                    if (op_ch != 'Q' and op_ch != 'U' and op_ch != 'u' and op_ch != 'L') return self.invalidParam(content_start);
                    self.pos += 1;
                    if (self.peek() != '}') return self.invalidParam(content_start);
                    self.pos += 1;
                    return self.makeParam(name, .{ .transform = op_ch }, index, indirect, all_keys);
                }
            }
        }

        const null_check = self.peek() == ':';
        if (null_check) self.pos += 1;

        const op_ch = self.peek() orelse return self.fail("unterminated parameter expansion", .{});
        if (op_ch == '}' and !null_check) {
            self.pos += 1;
            return self.makeParam(name, .plain, index, indirect, all_keys);
        }
        const op: ParamOp = switch (op_ch) {
            '-', '=', '?', '+' => blk: {
                self.pos += 1;
                const word = try self.parseBraceWord();
                break :blk switch (op_ch) {
                    '-' => .{ .default = .{ .null_check = null_check, .word = word } },
                    '=' => .{ .assign = .{ .null_check = null_check, .word = word } },
                    '?' => .{ .@"error" = .{ .null_check = null_check, .word = word } },
                    else => .{ .alternative = .{ .null_check = null_check, .word = word } },
                };
            },
            '%', '#' => blk: {
                if (null_check) return self.invalidParam(content_start);
                self.pos += 1;
                const longest = self.peek() == op_ch;
                if (longest) self.pos += 1;
                const pattern = try self.parseBraceWord();
                break :blk if (op_ch == '%')
                    .{ .trim_suffix = .{ .longest = longest, .pattern = pattern } }
                else
                    .{ .trim_prefix = .{ .longest = longest, .pattern = pattern } };
            },
            else => return self.invalidParam(content_start),
        };
        return self.makeParam(name, op, index, indirect, all_keys);
    }

    /// Consume the rest of a `${...}` whose operator this shell does not
    /// understand, and remember it for a runtime expansion error.
    ///
    /// POSIX makes a bad substitution an expansion error, not a syntax error:
    /// dash and bash accept it as long as the command containing it never
    /// runs. Keeping it in the tree lets flesh source files that contain
    /// foreign-shell snippets in dead branches (bash-completion's argcomplete
    /// hook is the practical example).
    fn invalidParam(self: *Parser, content_start: usize) Error!WordPart {
        _ = try self.parseWordUntil(stopBrace, true);
        if (self.peek() != '}') return self.fail("unterminated parameter expansion", .{});
        self.pos += 1;
        const raw = try self.arena.dupe(u8, self.s.items[content_start - 2 .. self.pos]);
        const prm = try self.arena.create(Param);
        prm.* = .{ .name = "", .op = .{ .invalid = raw }, .index = null, .indirect = false };
        return .{ .param = prm };
    }

    fn parseBraceWord(self: *Parser) Error!Word {
        const w = try self.parseWordUntil(stopBrace, true);
        if (self.peek() != '}') return self.fail("unterminated parameter expansion", .{});
        self.pos += 1;
        return w;
    }

    fn parseBacktick(self: *Parser) Error!WordPart {
        const start = self.pos;
        const res = self.parseBacktickInner();
        try self.mark(start, self.pos, .substitution);
        return res;
    }

    fn parseBacktickInner(self: *Parser) Error!WordPart {
        self.pos += 1;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.gpa);
        while (true) {
            const c = self.peek() orelse return self.fail("unterminated backquote", .{});
            if (c == '`') {
                self.pos += 1;
                break;
            }
            if (c == '\\') {
                if (self.peekAt(1)) |n| {
                    if (n == '$' or n == '`' or n == '\\' or (self.in_dquote and n == '"')) {
                        try text.append(self.gpa, n);
                        self.pos += 2;
                        continue;
                    }
                }
            }
            try text.append(self.gpa, c);
            self.pos += 1;
        }
        var sub = try self.subParser(text.items);
        defer sub.deinit();
        const prog = sub.parseAll() catch |e| {
            if (e == error.SyntaxError) return self.propagateDiag(&sub);
            return e;
        };
        return .{ .command_subst = prog };
    }
};

fn splitAssignment(arena: std.mem.Allocator, w: Word) !?Assignment {
    if (w.parts.len == 0) return null;
    const first = switch (w.parts[0]) {
        .literal => |s| s,
        else => return null,
    };
    const eq = std.mem.indexOfScalar(u8, first, '=') orelse return null;
    const name = first[0..eq];
    if (!isName(name)) return null;
    const rest = first[eq + 1 ..];
    var parts: std.ArrayList(WordPart) = .empty;
    if (rest.len > 0) {
        try parts.append(arena, .{ .literal = rest });
    }
    try parts.appendSlice(arena, w.parts[1..]);
    return Assignment.scalar(name, .{ .parts = try parts.toOwnedSlice(arena), .span = w.span });
}

const HeredocDelim = struct {
    text: []u8,
    quoted: bool,
};

fn heredocDelimiterRaw(allocator: std.mem.Allocator, raw: []const u8) !HeredocDelim {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var quoted = false;
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            '\\' => {
                if (i + 1 < raw.len) {
                    if (raw[i + 1] == '\n') {
                        i += 2;
                        continue;
                    }
                    quoted = true;
                    try out.append(allocator, raw[i + 1]);
                    i += 2;
                } else {
                    try out.append(allocator, '\\');
                    i += 1;
                }
            },
            '\'' => {
                quoted = true;
                i += 1;
                while (i < raw.len and raw[i] != '\'') : (i += 1) {
                    try out.append(allocator, raw[i]);
                }
                if (i < raw.len) i += 1;
            },
            '"' => {
                quoted = true;
                i += 1;
                while (i < raw.len and raw[i] != '"') {
                    if (raw[i] == '\\' and i + 1 < raw.len and
                        (raw[i + 1] == '$' or raw[i + 1] == '`' or raw[i + 1] == '"' or raw[i + 1] == '\\' or raw[i + 1] == '\n'))
                    {
                        if (raw[i + 1] != '\n') try out.append(allocator, raw[i + 1]);
                        i += 2;
                    } else {
                        try out.append(allocator, raw[i]);
                        i += 1;
                    }
                }
                if (i < raw.len) i += 1;
            },
            else => {
                try out.append(allocator, raw[i]);
                i += 1;
            },
        }
    }
    return .{ .text = try out.toOwnedSlice(allocator), .quoted = quoted };
}

fn digitVal(c: u8, radix: u32) ?u32 {
    const v: u32 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => return null,
    };
    return if (v < radix) v else null;
}

/// Decodes the body of `$'...'` (bash / POSIX 2024). A NUL ends the string.
pub fn ansiCUnescape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            try out.append(allocator, s[i]);
            i += 1;
            continue;
        }
        const e = s[i + 1];
        i += 2;
        switch (e) {
            'a' => try out.append(allocator, 0x07),
            'b' => try out.append(allocator, 0x08),
            'e', 'E' => try out.append(allocator, 0x1b),
            'f' => try out.append(allocator, 0x0c),
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'v' => try out.append(allocator, 0x0b),
            '\\', '\'', '"', '?' => try out.append(allocator, e),
            '0'...'7' => {
                var v: u32 = 0;
                var n: usize = 0;
                const start = i - 1;
                while (n < 3 and start + n < s.len) {
                    const d = digitVal(s[start + n], 8) orelse break;
                    v = v *% 8 +% d;
                    n += 1;
                }
                i = start + n;
                const b: u8 = @truncate(v);
                if (b == 0) break;
                try out.append(allocator, b);
            },
            'x' => {
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 2 and i + n < s.len) {
                    const d = digitVal(s[i + n], 16) orelse break;
                    v = v *% 16 +% d;
                    n += 1;
                }
                if (n == 0) {
                    try out.appendSlice(allocator, "\\x");
                    continue;
                }
                i += n;
                const b: u8 = @truncate(v);
                if (b == 0) break;
                try out.append(allocator, b);
            },
            'u', 'U' => {
                const max: usize = if (e == 'u') 4 else 8;
                var v: u32 = 0;
                var n: usize = 0;
                while (n < max and i + n < s.len) {
                    const d = digitVal(s[i + n], 16) orelse break;
                    v = v *% 16 +% d;
                    n += 1;
                }
                if (n == 0) {
                    try out.append(allocator, '\\');
                    try out.append(allocator, e);
                    continue;
                }
                i += n;
                if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) break;
                var buf: [4]u8 = undefined;
                const ulen = std.unicode.utf8Encode(@intCast(v), &buf) catch break;
                try out.appendSlice(allocator, buf[0..ulen]);
            },
            'c' => {
                if (i < s.len) {
                    const x = s[i];
                    i += 1;
                    const b: u8 = std.ascii.toUpper(x) ^ 0x40;
                    if (b == 0) break;
                    try out.append(allocator, b);
                } else {
                    try out.appendSlice(allocator, "\\c");
                }
            },
            else => {
                try out.append(allocator, '\\');
                try out.append(allocator, e);
            },
        }
    }
    return try out.toOwnedSlice(allocator);
}

// --- Tests ---

test "accepts common constructs" {
    const cases = [_][]const u8{
        "echo hello world",
        "a=1 b=2 env",
        "ls | grep x | wc -l",
        "true && false || echo no",
        "sleep 1 & wait",
        "if a; then b; elif c; then d; else e; fi",
        "while read x; do echo $x; done < file",
        "until false; do break; done",
        "for i in 1 2 3; do echo $i; done",
        "for i do echo $i; done",
        "case $x in a|b) echo ab;; (c) echo c;; *) ;; esac",
        "f() { echo f; }",
        "( cd /tmp && ls ) > out 2>&1",
        "echo ${x:-default} ${#x} ${x%%.*} $((1 + 2 * 3)) $(echo hi) `echo hi`",
        "echo 'single' \"double $x\" \\$escaped",
        "cat <<EOF\nhello $x\nEOF\necho after",
        "cat <<-'EOF'\n\tliteral $x\n\tEOF",
        "echo a # comment\n# whole line",
        "! true",
        "echo }",
    };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var p = try Parser.init(std.testing.allocator, arena.allocator(), src);
        defer p.deinit();
        _ = try p.parseAll();
    }
}

test "detects incomplete input" {
    const cases = [_][]const u8{
        "echo 'abc",
        "if true; then",
        "echo \"x",
        "cat <<EOF\nbody",
        "echo a |",
        "f() {",
        "echo $(ls",
    };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var p = try Parser.init(std.testing.allocator, arena.allocator(), src);
        defer p.deinit();
        try std.testing.expectError(error.SyntaxError, p.parseAll());
        try std.testing.expect(p.diag.incomplete);
    }
}

test "rejects bad syntax" {
    const cases = [_][]const u8{
        "fi",
        "echo a )",
        "if; then :; fi",
        "case x in a) ;; ;; esac",
        "; echo",
    };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var p = try Parser.init(std.testing.allocator, arena.allocator(), src);
        defer p.deinit();
        try std.testing.expectError(error.SyntaxError, p.parseAll());
        try std.testing.expect(!p.diag.incomplete);
    }
}

test "heredocs on one line are read in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(std.testing.allocator, arena.allocator(), "cat <<A <<B\na\nA\nb\nB\necho done\n");
    defer p.deinit();
    const prog = try p.parseAll();
    try std.testing.expectEqual(@as(usize, 2), prog.items.len);
}

test "aliases expand in command position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aliases: std.StringHashMapUnmanaged([]u8) = .empty;
    defer aliases.deinit(std.testing.allocator);
    try aliases.put(std.testing.allocator, "ll", @constCast("ls -l "));
    try aliases.put(std.testing.allocator, "ls", @constCast("ls -F"));
    try aliases.put(std.testing.allocator, "x", @constCast("/tmp"));

    var p = try Parser.init(std.testing.allocator, arena.allocator(), "ll x\nls\n");
    defer p.deinit();
    p.setAliases(&aliases);
    const prog = try p.parseAll();

    const sc0 = prog.items[0].and_or.first.commands[0].simple;
    try std.testing.expectEqual(@as(usize, 4), sc0.words.len);
    try std.testing.expectEqualStrings("ls", sc0.words[0].asLiteral().?);
    try std.testing.expectEqualStrings("-F", sc0.words[1].asLiteral().?);
    try std.testing.expectEqualStrings("-l", sc0.words[2].asLiteral().?);
    try std.testing.expectEqualStrings("/tmp", sc0.words[3].asLiteral().?);

    const sc1 = prog.items[1].and_or.first.commands[0].simple;
    try std.testing.expectEqual(@as(usize, 2), sc1.words.len);
}

test "records highlight tokens" {
    const src = "if true; then x=1 echo \"a $b\" | cat; fi # c";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.initWithTokens(std.testing.allocator, arena.allocator(), src);
    defer p.deinit();
    _ = try p.parseAll();
    const toks = try p.takeTokens();
    defer std.testing.allocator.free(toks);

    var kw_count: usize = 0;
    var cmd_count: usize = 0;
    var assign_count: usize = 0;
    var var_count: usize = 0;
    var str_count: usize = 0;
    var cmt_count: usize = 0;
    for (toks) |t| {
        const slice = src[t.span.start..t.span.end];
        switch (t.kind) {
            .keyword => kw_count += 1,
            .command => cmd_count += 1,
            .assignment => {
                try std.testing.expectEqualStrings("x=", slice);
                assign_count += 1;
            },
            .variable => {
                try std.testing.expectEqualStrings("$b", slice);
                var_count += 1;
            },
            .string => {
                try std.testing.expectEqualStrings("\"a $b\"", slice);
                str_count += 1;
            },
            .comment => {
                try std.testing.expectEqualStrings("# c", slice);
                cmt_count += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 3), kw_count);
    try std.testing.expectEqual(@as(usize, 3), cmd_count);
    try std.testing.expectEqual(@as(usize, 1), assign_count);
    try std.testing.expectEqual(@as(usize, 1), var_count);
    try std.testing.expectEqual(@as(usize, 1), str_count);
    try std.testing.expectEqual(@as(usize, 1), cmt_count);
}

test "assignments only before command name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Parser.init(std.testing.allocator, arena.allocator(), "a=1 echo b=2");
    defer p.deinit();
    const prog = try p.parseAll();
    const sc = prog.items[0].and_or.first.commands[0].simple;
    try std.testing.expectEqual(@as(usize, 1), sc.assignments.len);
    try std.testing.expectEqual(@as(usize, 2), sc.words.len);
}

test "ansi c escapes" {
    const a = std.testing.allocator;
    const s1 = try ansiCUnescape(a, "a\\tb\\n");
    defer a.free(s1);
    try std.testing.expectEqualStrings("a\tb\n", s1);

    const s2 = try ansiCUnescape(a, "\\x41\\101\\u00e9\\U0001F600");
    defer a.free(s2);
    try std.testing.expectEqualStrings("AA\u{e9}\u{1F600}", s2);

    const s3 = try ansiCUnescape(a, "\\'\\\\\\cA\\q");
    defer a.free(s3);
    try std.testing.expectEqualStrings("'\\\x01\\q", s3);

    const s4 = try ansiCUnescape(a, "ab\\0cd");
    defer a.free(s4);
    try std.testing.expectEqualStrings("ab", s4);
}
