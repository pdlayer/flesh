//! Shell Abstract Syntax Tree (AST).
//! All AST slices and strings are arena-allocated so an entire parsed command
//! or script is freed in O(1).

const std = @import("std");

/// Byte offsets into the parsed source. Kept on words so diagnostics and
/// syntax highlighting can point at the exact text.
pub const Span = struct {
    start: usize = 0,
    end: usize = 0,
};

pub const Program = struct {
    items: []ListItem = &.{},
};

pub const ListItem = struct {
    and_or: AndOr,
    background: bool = false,
};

pub const AndOr = struct {
    first: Pipeline,
    rest: []AndOrRest = &.{},
};

pub const AndOrRest = struct {
    op: AndOrOp,
    pipeline: Pipeline,
};

pub const AndOrOp = enum {
    @"and",
    @"or",
};

pub const Pipeline = struct {
    negated: bool = false,
    /// `time pipeline`: print elapsed/user/sys after it finishes.
    timed: bool = false,
    /// `time -p`: use the POSIX format instead of TIMEFORMAT.
    timed_posix: bool = false,
    commands: []Command = &.{},
    /// For each pipe between `commands[i]` and `commands[i + 1]`, true for
    /// `|&` (pipe both stdout and stderr, bash) and false for `|`.
    pipe_stderr: []bool = &.{},
};

pub const Command = union(enum) {
    simple: SimpleCommand,
    compound: struct {
        cmd: *CompoundCommand,
        redirects: []Redirect = &.{},
    },
    function_def: *FunctionDef,
};

pub const FunctionDef = struct {
    name: []const u8,
    body: Command,
    /// The definition as written, for `declare -f` and `type`.
    source: []const u8,
};

pub const SimpleCommand = struct {
    assignments: []Assignment = &.{},
    words: []Word = &.{},
    redirects: []Redirect = &.{},
    /// `local a=(1 2)` and friends: array assignments given as arguments to
    /// a declaration command, applied after it ran (bash).
    decl_assignments: []Assignment = &.{},
    /// 1-based source line, for error messages and LINENO.
    line: usize = 1,
};

pub const Assignment = struct {
    name: []const u8,
    value: Word = .{},
    /// `a[i]=v`
    index: ?Word = null,
    /// `a=(x y z)`
    array: ?[]Word = null,
    /// `a+=v` / `a+=(v)`
    append: bool = false,

    pub fn scalar(name: []const u8, value: Word) Assignment {
        return .{ .name = name, .value = value };
    }
};

pub const IfBranch = struct {
    cond: Program,
    body: Program,
};

pub const CompoundCommand = union(enum) {
    brace: Program,
    subshell: Program,
    @"if": struct {
        branches: []IfBranch,
        otherwise: ?Program = null,
    },
    loop: struct {
        kind: LoopKind,
        cond: Program,
        body: Program,
    },
    @"for": struct {
        @"var": []const u8,
        /// null means "for name do": iterate over the positional parameters.
        words: ?[]Word = null,
        body: Program,
    },
    /// `select name [in words]; do ...; done` (bash/ksh).
    select: struct {
        @"var": []const u8,
        words: ?[]Word = null,
        body: Program,
    },
    case: struct {
        word: Word,
        arms: []CaseArm,
    },
    /// `[[ ... ]]`
    cond: *CondExpr,
    /// `(( ... ))`: true when the expression is non-zero.
    arith: Word,
    /// `for (( init; cond; step ))`
    arith_for: struct {
        init: Word,
        cond: Word,
        step: Word,
        body: Program,
    },
};

pub const CondExpr = union(enum) {
    @"and": struct { lhs: *CondExpr, rhs: *CondExpr },
    @"or": struct { lhs: *CondExpr, rhs: *CondExpr },
    not: *CondExpr,
    /// A lone word: true when not empty.
    word: Word,
    unary: struct { op: []const u8, word: Word },
    /// For `==`/`!=` the right side is a pattern, for `=~` a regex.
    binary: struct { lhs: Word, op: []const u8, rhs: Word },
};

pub const LoopKind = enum {
    @"while",
    until,
};

pub const CaseArm = struct {
    patterns: []Word,
    body: Program,
    end: CaseEnd = .@"break",
};

/// How a `case` arm ends.
pub const CaseEnd = enum {
    /// `;;` (or the last arm before `esac`): stop.
    @"break",
    /// `;&` (bash): run the next arm's body too, without testing it.
    fall_through,
    /// `;;&` (bash): go on testing the following patterns.
    test_next,
};

pub const Redirect = struct {
    fd: ?i32 = null,
    /// `{name}>file`: allocate a descriptor and store its number in `name`.
    fd_var: ?[]const u8 = null,
    op: RedirOp,
    /// For here-documents this is the body, not the delimiter.
    target: Word,
};

pub const RedirOp = enum {
    input, // <
    output, // >
    clobber, // >|
    append, // >>
    read_write, // <>
    dup_input, // <&
    dup_output, // >&
    here_doc, // << and <<-
    here_string, // <<< (bash)
    output_both, // &> (bash)
    append_both, // &>> (bash)
};

pub const Word = struct {
    parts: []WordPart = &.{},
    span: Span = .{},

    /// The word's text when it is a single unquoted literal.
    pub fn asLiteral(self: Word) ?[]const u8 {
        if (self.parts.len == 1) {
            return switch (self.parts[0]) {
                .literal => |s| s,
                else => null,
            };
        }
        return null;
    }
};

pub const WordPart = union(enum) {
    /// Unquoted text: subject to globbing and tilde expansion.
    literal: []const u8,
    /// Text protected by single quotes or a backslash.
    quoted: []const u8,
    double_quoted: []WordPart,
    param: *Param,
    command_subst: Program,
    arith: Word,
    /// `<(cmd)` or `>(cmd)` (bash): expands to a /dev/fd path.
    proc_subst: struct { output: bool, prog: Program },
};

pub const Param = struct {
    name: []const u8,
    op: ParamOp = .plain,
    /// `${a[i]}`; `@` and `*` select all elements.
    index: ?Word = null,
    /// `${!name}`: the value names the variable to use.
    indirect: bool = false,

    pub fn plain(name: []const u8) Param {
        return .{ .name = name };
    }
};

pub const ReplaceMode = enum {
    first,
    all,
    prefix,
    suffix,
};

pub const ParamOp = union(enum) {
    plain,
    length,
    /// A `${...}` whose operator this shell does not understand. The syntax
    /// is kept in the tree so the parser can continue; the error is raised
    /// only if the expansion is actually performed (see expand.zig). This
    /// matches bash and dash, and lets files with foreign-shell syntax in
    /// dead branches load.
    invalid: []const u8,
    default: struct { null_check: bool, word: Word },
    assign: struct { null_check: bool, word: Word },
    @"error": struct { null_check: bool, word: Word },
    alternative: struct { null_check: bool, word: Word },
    trim_suffix: struct { longest: bool, pattern: Word },
    trim_prefix: struct { longest: bool, pattern: Word },
    /// `${v:offset:length}` (bash)
    substring: struct { offset: Word, length: ?Word },
    /// `${v/pat/rep}` and variants (bash)
    replace: struct { mode: ReplaceMode, pattern: Word, with: Word },
    /// `${v^}` `${v^^}` `${v,}` `${v,,}` (bash)
    case_conv: struct { upper: bool, all: bool },
    /// `${v@Q}` `${v@U}` `${v@u}` `${v@L}` (bash)
    transform: u8,
    /// `${!a[@]}`: the keys of an array (bash)
    keys,
};

/// Returns true for names that may be used as shell variables.
pub fn isName(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] != '_' and !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| {
        if (c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

// --- Deep clone helpers (used when storing a FunctionDef in its own arena) ---

pub fn cloneFunctionDef(a: std.mem.Allocator, f: *const FunctionDef) !FunctionDef {
    return .{
        .name = try a.dupe(u8, f.name),
        .body = try cloneCommand(a, f.body),
        .source = try a.dupe(u8, f.source),
    };
}

pub fn cloneProgram(a: std.mem.Allocator, p: Program) std.mem.Allocator.Error!Program {
    const items = try a.alloc(ListItem, p.items.len);
    for (p.items, 0..) |it, i| {
        items[i] = .{
            .and_or = try cloneAndOr(a, it.and_or),
            .background = it.background,
        };
    }
    return .{ .items = items };
}

fn cloneAndOr(a: std.mem.Allocator, ao: AndOr) std.mem.Allocator.Error!AndOr {
    const rest = try a.alloc(AndOrRest, ao.rest.len);
    for (ao.rest, 0..) |r, i| {
        rest[i] = .{ .op = r.op, .pipeline = try clonePipeline(a, r.pipeline) };
    }
    return .{
        .first = try clonePipeline(a, ao.first),
        .rest = rest,
    };
}

fn clonePipeline(a: std.mem.Allocator, pl: Pipeline) std.mem.Allocator.Error!Pipeline {
    const cmds = try a.alloc(Command, pl.commands.len);
    for (pl.commands, 0..) |c, i| {
        cmds[i] = try cloneCommand(a, c);
    }
    return .{
        .negated = pl.negated,
        .commands = cmds,
        .pipe_stderr = try a.dupe(bool, pl.pipe_stderr),
    };
}

fn cloneCommand(a: std.mem.Allocator, c: Command) std.mem.Allocator.Error!Command {
    return switch (c) {
        .simple => |sc| .{ .simple = try cloneSimple(a, sc) },
        .compound => |comp| blk: {
            const ptr = try a.create(CompoundCommand);
            ptr.* = try cloneCompound(a, comp.cmd.*);
            break :blk .{ .compound = .{
                .cmd = ptr,
                .redirects = try cloneRedirects(a, comp.redirects),
            } };
        },
        .function_def => |fd| blk: {
            const ptr = try a.create(FunctionDef);
            ptr.* = try cloneFunctionDef(a, fd);
            break :blk .{ .function_def = ptr };
        },
    };
}

fn cloneSimple(a: std.mem.Allocator, sc: SimpleCommand) std.mem.Allocator.Error!SimpleCommand {
    return .{
        .assignments = try cloneAssignments(a, sc.assignments),
        .words = try cloneWords(a, sc.words),
        .redirects = try cloneRedirects(a, sc.redirects),
        .decl_assignments = try cloneAssignments(a, sc.decl_assignments),
        .line = sc.line,
    };
}

fn cloneAssignments(a: std.mem.Allocator, xs: []const Assignment) std.mem.Allocator.Error![]Assignment {
    const out = try a.alloc(Assignment, xs.len);
    for (xs, 0..) |x, i| {
        out[i] = .{
            .name = try a.dupe(u8, x.name),
            .value = try cloneWord(a, x.value),
            .index = if (x.index) |idx| try cloneWord(a, idx) else null,
            .array = if (x.array) |arr| try cloneWords(a, arr) else null,
            .append = x.append,
        };
    }
    return out;
}

fn cloneRedirects(a: std.mem.Allocator, xs: []const Redirect) std.mem.Allocator.Error![]Redirect {
    const out = try a.alloc(Redirect, xs.len);
    for (xs, 0..) |r, i| {
        out[i] = .{
            .fd = r.fd,
            .fd_var = if (r.fd_var) |v| try a.dupe(u8, v) else null,
            .op = r.op,
            .target = try cloneWord(a, r.target),
        };
    }
    return out;
}

fn cloneWords(a: std.mem.Allocator, xs: []const Word) std.mem.Allocator.Error![]Word {
    const out = try a.alloc(Word, xs.len);
    for (xs, 0..) |w, i| {
        out[i] = try cloneWord(a, w);
    }
    return out;
}

fn cloneWord(a: std.mem.Allocator, w: Word) std.mem.Allocator.Error!Word {
    return .{
        .parts = try cloneWordParts(a, w.parts),
        .span = w.span,
    };
}

fn cloneWordParts(a: std.mem.Allocator, parts: []const WordPart) std.mem.Allocator.Error![]WordPart {
    const out = try a.alloc(WordPart, parts.len);
    for (parts, 0..) |p, i| {
        out[i] = switch (p) {
            .literal => |s| .{ .literal = try a.dupe(u8, s) },
            .quoted => |s| .{ .quoted = try a.dupe(u8, s) },
            .double_quoted => |dq| .{ .double_quoted = try cloneWordParts(a, dq) },
            .param => |prm| blk: {
                const ptr = try a.create(Param);
                ptr.* = try cloneParam(a, prm.*);
                break :blk .{ .param = ptr };
            },
            .command_subst => |prog| .{ .command_subst = try cloneProgram(a, prog) },
            .arith => |w| .{ .arith = try cloneWord(a, w) },
            .proc_subst => |ps| .{ .proc_subst = .{
                .output = ps.output,
                .prog = try cloneProgram(a, ps.prog),
            } },
        };
    }
    return out;
}

fn cloneParam(a: std.mem.Allocator, p: Param) std.mem.Allocator.Error!Param {
    return .{
        .name = try a.dupe(u8, p.name),
        .op = switch (p.op) {
            .plain => .plain,
            .length => .length,
            .keys => .keys,
            .invalid => |s| .{ .invalid = try a.dupe(u8, s) },
            .case_conv => |cc| .{ .case_conv = cc },
            .transform => |t| .{ .transform = t },
            .default => |d| .{ .default = .{ .null_check = d.null_check, .word = try cloneWord(a, d.word) } },
            .assign => |d| .{ .assign = .{ .null_check = d.null_check, .word = try cloneWord(a, d.word) } },
            .@"error" => |d| .{ .@"error" = .{ .null_check = d.null_check, .word = try cloneWord(a, d.word) } },
            .alternative => |d| .{ .alternative = .{ .null_check = d.null_check, .word = try cloneWord(a, d.word) } },
            .trim_suffix => |t| .{ .trim_suffix = .{ .longest = t.longest, .pattern = try cloneWord(a, t.pattern) } },
            .trim_prefix => |t| .{ .trim_prefix = .{ .longest = t.longest, .pattern = try cloneWord(a, t.pattern) } },
            .substring => |s| .{ .substring = .{
                .offset = try cloneWord(a, s.offset),
                .length = if (s.length) |l| try cloneWord(a, l) else null,
            } },
            .replace => |r| .{ .replace = .{
                .mode = r.mode,
                .pattern = try cloneWord(a, r.pattern),
                .with = try cloneWord(a, r.with),
            } },
        },
        .index = if (p.index) |idx| try cloneWord(a, idx) else null,
        .indirect = p.indirect,
    };
}

fn cloneCompound(a: std.mem.Allocator, cc: CompoundCommand) std.mem.Allocator.Error!CompoundCommand {
    return switch (cc) {
        .brace => |p| .{ .brace = try cloneProgram(a, p) },
        .subshell => |p| .{ .subshell = try cloneProgram(a, p) },
        .@"if" => |iff| blk: {
            const branches = try a.alloc(IfBranch, iff.branches.len);
            for (iff.branches, 0..) |b, i| {
                branches[i] = .{
                    .cond = try cloneProgram(a, b.cond),
                    .body = try cloneProgram(a, b.body),
                };
            }
            break :blk .{ .@"if" = .{
                .branches = branches,
                .otherwise = if (iff.otherwise) |o| try cloneProgram(a, o) else null,
            } };
        },
        .loop => |lp| .{ .loop = .{
            .kind = lp.kind,
            .cond = try cloneProgram(a, lp.cond),
            .body = try cloneProgram(a, lp.body),
        } },
        .@"for" => |f| .{ .@"for" = .{
            .@"var" = try a.dupe(u8, f.@"var"),
            .words = if (f.words) |ws| try cloneWords(a, ws) else null,
            .body = try cloneProgram(a, f.body),
        } },
        .select => |f| .{ .select = .{
            .@"var" = try a.dupe(u8, f.@"var"),
            .words = if (f.words) |ws| try cloneWords(a, ws) else null,
            .body = try cloneProgram(a, f.body),
        } },
        .case => |cs| blk: {
            const arms = try a.alloc(CaseArm, cs.arms.len);
            for (cs.arms, 0..) |arm, i| {
                arms[i] = .{
                    .patterns = try cloneWords(a, arm.patterns),
                    .body = try cloneProgram(a, arm.body),
                    .end = arm.end,
                };
            }
            break :blk .{ .case = .{
                .word = try cloneWord(a, cs.word),
                .arms = arms,
            } };
        },
        .cond => |ce| blk: {
            const ptr = try a.create(CondExpr);
            ptr.* = try cloneCondExpr(a, ce.*);
            break :blk .{ .cond = ptr };
        },
        .arith => |w| .{ .arith = try cloneWord(a, w) },
        .arith_for => |af| .{ .arith_for = .{
            .init = try cloneWord(a, af.init),
            .cond = try cloneWord(a, af.cond),
            .step = try cloneWord(a, af.step),
            .body = try cloneProgram(a, af.body),
        } },
    };
}

fn cloneCondExpr(a: std.mem.Allocator, ce: CondExpr) std.mem.Allocator.Error!CondExpr {
    return switch (ce) {
        .@"and" => |x| blk: {
            const l = try a.create(CondExpr);
            l.* = try cloneCondExpr(a, x.lhs.*);
            const r = try a.create(CondExpr);
            r.* = try cloneCondExpr(a, x.rhs.*);
            break :blk .{ .@"and" = .{ .lhs = l, .rhs = r } };
        },
        .@"or" => |x| blk: {
            const l = try a.create(CondExpr);
            l.* = try cloneCondExpr(a, x.lhs.*);
            const r = try a.create(CondExpr);
            r.* = try cloneCondExpr(a, x.rhs.*);
            break :blk .{ .@"or" = .{ .lhs = l, .rhs = r } };
        },
        .not => |x| blk: {
            const inner = try a.create(CondExpr);
            inner.* = try cloneCondExpr(a, x.*);
            break :blk .{ .not = inner };
        },
        .word => |w| .{ .word = try cloneWord(a, w) },
        .unary => |u| .{ .unary = .{ .op = try a.dupe(u8, u.op), .word = try cloneWord(a, u.word) } },
        .binary => |b| .{ .binary = .{
            .lhs = try cloneWord(a, b.lhs),
            .op = try a.dupe(u8, b.op),
            .rhs = try cloneWord(a, b.rhs),
        } },
    };
}
