//! Core Shell state: variables, arrays, options, shopt, local scopes,
//! functions (ref-counted arenas), builtins, aliases, traps, jobs, history.

const std = @import("std");
const posix = std.posix;
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const pattern = @import("pattern.zig");
const sys = @import("sys.zig");
const history_mod = @import("history.zig");
const jobs_mod = @import("jobs.zig");
const traps_mod = @import("traps.zig");
const arith = @import("arith.zig");
const exec_mod = @import("exec.zig");
const expand_mod = @import("expand.zig");

pub const BuiltinFn = *const fn (sh: *Shell, args: []const []const u8) i32;

pub const Builtin = struct {
    run: BuiltinFn,
    /// POSIX "special" builtins: found before functions, variable assignments
    /// persist, and errors are fatal to non-interactive scripts.
    special: bool = false,
};

pub const IndexedEntry = struct { key: i64, val: []u8 };
pub const AssocEntry = struct { key: []u8, val: []u8 };

pub const Array = union(enum) {
    indexed: std.AutoHashMapUnmanaged(i64, []u8),
    assoc: std.StringHashMapUnmanaged([]u8),

    pub fn isEmpty(self: *const Array) bool {
        return switch (self.*) {
            .indexed => |m| m.count() == 0,
            .assoc => |m| m.count() == 0,
        };
    }

    pub fn deinit(self: *Array, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .indexed => |*m| {
                var it = m.valueIterator();
                while (it.next()) |v| allocator.free(v.*);
                m.deinit(allocator);
            },
            .assoc => |*m| {
                var it = m.iterator();
                while (it.next()) |kv| {
                    allocator.free(kv.key_ptr.*);
                    allocator.free(kv.value_ptr.*);
                }
                m.deinit(allocator);
            },
        }
    }

    pub fn clone(self: *const Array, allocator: std.mem.Allocator) !Array {
        switch (self.*) {
            .indexed => |m| {
                var out: std.AutoHashMapUnmanaged(i64, []u8) = .empty;
                errdefer {
                    var vit = out.valueIterator();
                    while (vit.next()) |v| allocator.free(v.*);
                    out.deinit(allocator);
                }
                var it = m.iterator();
                while (it.next()) |kv| {
                    try out.put(allocator, kv.key_ptr.*, try allocator.dupe(u8, kv.value_ptr.*));
                }
                return .{ .indexed = out };
            },
            .assoc => |m| {
                var out: std.StringHashMapUnmanaged([]u8) = .empty;
                errdefer {
                    var oit = out.iterator();
                    while (oit.next()) |kv| {
                        allocator.free(kv.key_ptr.*);
                        allocator.free(kv.value_ptr.*);
                    }
                    out.deinit(allocator);
                }
                var it = m.iterator();
                while (it.next()) |kv| {
                    const k = try allocator.dupe(u8, kv.key_ptr.*);
                    errdefer allocator.free(k);
                    const v = try allocator.dupe(u8, kv.value_ptr.*);
                    try out.put(allocator, k, v);
                }
                return .{ .assoc = out };
            },
        }
    }
};

pub const Var = struct {
    value: ?[]u8 = null,
    exported: bool = false,
    readonly: bool = false,
    array: ?Array = null,
    integer: bool = false,
    lower: bool = false,
    upper: bool = false,
    nameref: bool = false,

    pub fn isSet(self: *const Var) bool {
        if (self.value != null) return true;
        if (self.array) |*a| return !a.isEmpty();
        return false;
    }

    pub fn deinit(self: *Var, allocator: std.mem.Allocator) void {
        if (self.value) |v| allocator.free(v);
        if (self.array) |*a| a.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: *const Var, allocator: std.mem.Allocator) !Var {
        const val = if (self.value) |v| try allocator.dupe(u8, v) else null;
        errdefer if (val) |v| allocator.free(v);
        const arr = if (self.array) |*a| try a.clone(allocator) else null;
        return .{
            .value = val,
            .exported = self.exported,
            .readonly = self.readonly,
            .array = arr,
            .integer = self.integer,
            .lower = self.lower,
            .upper = self.upper,
            .nameref = self.nameref,
        };
    }
};

pub const OptionSpec = struct { name: []const u8, flag: ?u8 };

pub const option_names = [_]OptionSpec{
    .{ .name = "allexport", .flag = 'a' },
    .{ .name = "errexit", .flag = 'e' },
    .{ .name = "errtrace", .flag = 'E' },
    .{ .name = "noglob", .flag = 'f' },
    .{ .name = "noexec", .flag = 'n' },
    .{ .name = "nounset", .flag = 'u' },
    .{ .name = "verbose", .flag = 'v' },
    .{ .name = "xtrace", .flag = 'x' },
    .{ .name = "noclobber", .flag = 'C' },
    .{ .name = "pipefail", .flag = null },
    .{ .name = "monitor", .flag = 'm' },
    .{ .name = "highlight", .flag = null },
    .{ .name = "suggest", .flag = null },
    .{ .name = "vi", .flag = null },
    .{ .name = "emacs", .flag = null },
    .{ .name = "autocd", .flag = null },
    .{ .name = "bashcomp", .flag = null },
    .{ .name = "bash", .flag = null },
    .{ .name = "dbracket", .flag = null },
    .{ .name = "arrays", .flag = null },
    .{ .name = "assoc", .flag = null },
    .{ .name = "local", .flag = null },
    .{ .name = "source", .flag = null },
    .{ .name = "brace", .flag = null },
    .{ .name = "herestring", .flag = null },
    .{ .name = "subst", .flag = null },
    .{ .name = "procsubst", .flag = null },
    .{ .name = "arithfor", .flag = null },
    .{ .name = "ampredir", .flag = null },
    .{ .name = "posix", .flag = null },
    .{ .name = "history", .flag = null },
    .{ .name = "notify", .flag = null },
};

pub const shopt_names = [_][]const u8{
    "autocd", "dotglob", "extglob", "failglob", "globstar", "nocaseglob", "nocasematch", "nullglob",
};

pub const ShoptCompat = struct { name: []const u8, default: bool };

pub const shopt_compat = [_]ShoptCompat{
    .{ .name = "cdspell", .default = false },
    .{ .name = "checkhash", .default = false },
    .{ .name = "checkjobs", .default = false },
    .{ .name = "checkwinsize", .default = true },
    .{ .name = "cmdhist", .default = true },
    .{ .name = "complete_fullquote", .default = true },
    .{ .name = "direxpand", .default = false },
    .{ .name = "dirspell", .default = false },
    .{ .name = "expand_aliases", .default = true },
    .{ .name = "extquote", .default = true },
    .{ .name = "force_fignore", .default = true },
    .{ .name = "histappend", .default = false },
    .{ .name = "histreedit", .default = false },
    .{ .name = "histverify", .default = false },
    .{ .name = "hostcomplete", .default = true },
    .{ .name = "interactive_comments", .default = true },
    .{ .name = "lithist", .default = false },
    .{ .name = "no_empty_cmd_completion", .default = false },
    .{ .name = "progcomp", .default = true },
    .{ .name = "progcomp_alias", .default = false },
    .{ .name = "promptvars", .default = true },
    .{ .name = "sourcepath", .default = true },
};

pub const bash_features = [_][]const u8{
    "dbracket", "arrays", "assoc", "local", "source", "brace", "herestring", "subst", "procsubst", "arithfor", "ampredir",
};

pub const Options = struct {
    allexport: bool = false,
    errexit: bool = false,
    errtrace: bool = false,
    noglob: bool = false,
    noexec: bool = false,
    nounset: bool = false,
    verbose: bool = false,
    xtrace: bool = false,
    noclobber: bool = false,
    pipefail: bool = false,
    monitor: bool = false,
    highlight: bool = false,
    suggest: bool = false,
    vi: bool = false,
    autocd: bool = false,
    bashcomp: bool = false,
    dbracket: bool = false,
    arrays: bool = false,
    assoc: bool = false,
    local: bool = false,
    source: bool = false,
    brace: bool = false,
    herestring: bool = false,
    subst: bool = false,
    procsubst: bool = false,
    arithfor: bool = false,
    ampredir: bool = false,
    interactive: bool = false,
    extglob: bool = false,
    nullglob: bool = false,
    failglob: bool = false,
    dotglob: bool = false,
    nocaseglob: bool = false,
    nocasematch: bool = false,
    globstar: bool = false,
    shopt_other: std.StringHashMapUnmanaged(bool) = .empty,
    posix: bool = false,
    history: bool = true,
    notify: bool = false,

    pub fn deinit(self: *Options, allocator: std.mem.Allocator) void {
        var it = self.shopt_other.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.shopt_other.deinit(allocator);
    }

    pub fn shoptGet(self: *const Options, name: []const u8) ?bool {
        if (std.mem.eql(u8, name, "autocd")) return self.autocd;
        if (std.mem.eql(u8, name, "extglob")) return self.extglob;
        if (std.mem.eql(u8, name, "nullglob")) return self.nullglob;
        if (std.mem.eql(u8, name, "failglob")) return self.failglob;
        if (std.mem.eql(u8, name, "dotglob")) return self.dotglob;
        if (std.mem.eql(u8, name, "nocaseglob")) return self.nocaseglob;
        if (std.mem.eql(u8, name, "nocasematch")) return self.nocasematch;
        if (std.mem.eql(u8, name, "globstar")) return self.globstar;
        for (shopt_compat) |c| {
            if (std.mem.eql(u8, c.name, name)) {
                return self.shopt_other.get(name) orelse c.default;
            }
        }
        return null;
    }

    pub fn shoptSet(self: *Options, allocator: std.mem.Allocator, name: []const u8, on: bool) !bool {
        if (std.mem.eql(u8, name, "autocd")) {
            self.autocd = on;
            return true;
        }
        if (std.mem.eql(u8, name, "extglob")) {
            self.extglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "nullglob")) {
            self.nullglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "failglob")) {
            self.failglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "dotglob")) {
            self.dotglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "nocaseglob")) {
            self.nocaseglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "nocasematch")) {
            self.nocasematch = on;
            return true;
        }
        if (std.mem.eql(u8, name, "globstar")) {
            self.globstar = on;
            return true;
        }
        for (shopt_compat) |c| {
            if (std.mem.eql(u8, c.name, name)) {
                if (on == c.default) {
                    if (self.shopt_other.fetchRemove(name)) |kv| allocator.free(kv.key);
                } else {
                    const gop = try self.shopt_other.getOrPut(allocator, name);
                    if (!gop.found_existing) {
                        gop.key_ptr.* = try allocator.dupe(u8, name);
                    }
                    gop.value_ptr.* = on;
                }
                return true;
            }
        }
        return false;
    }

    pub fn matchOpts(self: *const Options, casematch: bool) pattern.MatchOpts {
        return .{ .extglob = self.extglob, .nocase = casematch and self.nocasematch };
    }

    pub fn globOpts(self: *const Options) pattern.GlobOpts {
        return .{
            .matching = .{ .extglob = self.extglob, .nocase = self.nocaseglob },
            .dotglob = self.dotglob,
            .globstar = self.globstar,
        };
    }

    pub fn get(self: *const Options, name: []const u8) ?bool {
        if (std.mem.eql(u8, name, "allexport")) return self.allexport;
        if (std.mem.eql(u8, name, "errexit")) return self.errexit;
        if (std.mem.eql(u8, name, "errtrace")) return self.errtrace;
        if (std.mem.eql(u8, name, "noglob")) return self.noglob;
        if (std.mem.eql(u8, name, "noexec")) return self.noexec;
        if (std.mem.eql(u8, name, "nounset")) return self.nounset;
        if (std.mem.eql(u8, name, "verbose")) return self.verbose;
        if (std.mem.eql(u8, name, "xtrace")) return self.xtrace;
        if (std.mem.eql(u8, name, "noclobber")) return self.noclobber;
        if (std.mem.eql(u8, name, "pipefail")) return self.pipefail;
        if (std.mem.eql(u8, name, "monitor")) return self.monitor;
        if (std.mem.eql(u8, name, "highlight")) return self.highlight;
        if (std.mem.eql(u8, name, "suggest")) return self.suggest;
        if (std.mem.eql(u8, name, "vi")) return self.vi;
        if (std.mem.eql(u8, name, "emacs")) return !self.vi;
        if (std.mem.eql(u8, name, "autocd")) return self.autocd;
        if (std.mem.eql(u8, name, "bashcomp")) return self.bashcomp;
        if (std.mem.eql(u8, name, "bash")) {
            for (bash_features) |f| {
                if (self.get(f) != true) return false;
            }
            return true;
        }
        if (std.mem.eql(u8, name, "dbracket")) return self.dbracket;
        if (std.mem.eql(u8, name, "arrays")) return self.arrays;
        if (std.mem.eql(u8, name, "assoc")) return self.assoc;
        if (std.mem.eql(u8, name, "local")) return self.local;
        if (std.mem.eql(u8, name, "source")) return self.source;
        if (std.mem.eql(u8, name, "brace")) return self.brace;
        if (std.mem.eql(u8, name, "herestring")) return self.herestring;
        if (std.mem.eql(u8, name, "subst")) return self.subst;
        if (std.mem.eql(u8, name, "procsubst")) return self.procsubst;
        if (std.mem.eql(u8, name, "arithfor")) return self.arithfor;
        if (std.mem.eql(u8, name, "ampredir")) return self.ampredir;
        if (std.mem.eql(u8, name, "posix")) return self.posix;
        if (std.mem.eql(u8, name, "history")) return self.history;
        if (std.mem.eql(u8, name, "notify")) return self.notify;
        return null;
    }

    pub fn set(self: *Options, name: []const u8, on: bool) bool {
        if (std.mem.eql(u8, name, "bash")) {
            for (bash_features) |f| _ = self.set(f, on);
            return true;
        }
        if (std.mem.eql(u8, name, "emacs")) {
            self.vi = !on;
            return true;
        }
        if (std.mem.eql(u8, name, "dbracket")) {
            self.dbracket = on;
            return true;
        }
        if (std.mem.eql(u8, name, "arrays")) {
            self.arrays = on;
            return true;
        }
        if (std.mem.eql(u8, name, "assoc")) {
            self.assoc = on;
            return true;
        }
        if (std.mem.eql(u8, name, "local")) {
            self.local = on;
            return true;
        }
        if (std.mem.eql(u8, name, "source")) {
            self.source = on;
            return true;
        }
        if (std.mem.eql(u8, name, "brace")) {
            self.brace = on;
            return true;
        }
        if (std.mem.eql(u8, name, "herestring")) {
            self.herestring = on;
            return true;
        }
        if (std.mem.eql(u8, name, "subst")) {
            self.subst = on;
            return true;
        }
        if (std.mem.eql(u8, name, "procsubst")) {
            self.procsubst = on;
            return true;
        }
        if (std.mem.eql(u8, name, "arithfor")) {
            self.arithfor = on;
            return true;
        }
        if (std.mem.eql(u8, name, "ampredir")) {
            self.ampredir = on;
            return true;
        }
        if (std.mem.eql(u8, name, "posix")) {
            self.posix = on;
            return true;
        }
        if (std.mem.eql(u8, name, "history")) {
            self.history = on;
            return true;
        }
        if (std.mem.eql(u8, name, "notify")) {
            self.notify = on;
            return true;
        }
        if (std.mem.eql(u8, name, "allexport")) {
            self.allexport = on;
            return true;
        }
        if (std.mem.eql(u8, name, "errexit")) {
            self.errexit = on;
            return true;
        }
        if (std.mem.eql(u8, name, "errtrace")) {
            self.errtrace = on;
            return true;
        }
        if (std.mem.eql(u8, name, "noglob")) {
            self.noglob = on;
            return true;
        }
        if (std.mem.eql(u8, name, "noexec")) {
            self.noexec = on;
            return true;
        }
        if (std.mem.eql(u8, name, "nounset")) {
            self.nounset = on;
            return true;
        }
        if (std.mem.eql(u8, name, "verbose")) {
            self.verbose = on;
            return true;
        }
        if (std.mem.eql(u8, name, "xtrace")) {
            self.xtrace = on;
            return true;
        }
        if (std.mem.eql(u8, name, "noclobber")) {
            self.noclobber = on;
            return true;
        }
        if (std.mem.eql(u8, name, "pipefail")) {
            self.pipefail = on;
            return true;
        }
        if (std.mem.eql(u8, name, "monitor")) {
            self.monitor = on;
            return true;
        }
        if (std.mem.eql(u8, name, "highlight")) {
            self.highlight = on;
            return true;
        }
        if (std.mem.eql(u8, name, "suggest")) {
            self.suggest = on;
            return true;
        }
        if (std.mem.eql(u8, name, "vi")) {
            self.vi = on;
            return true;
        }
        if (std.mem.eql(u8, name, "autocd")) {
            self.autocd = on;
            return true;
        }
        if (std.mem.eql(u8, name, "bashcomp")) {
            self.bashcomp = on;
            return true;
        }
        return false;
    }

    pub fn features(self: *const Options) parser.Features {
        return .{
            .dbracket = self.dbracket,
            .arrays = self.arrays or self.assoc,
            .herestring = self.herestring,
            .subst = self.subst,
            .procsubst = self.procsubst,
            .arithfor = self.arithfor,
            .extglob = self.extglob,
            .ampredir = self.ampredir,
        };
    }

    pub fn nameOfFlag(c: u8) ?[]const u8 {
        for (option_names) |spec| {
            if (spec.flag == c) return spec.name;
        }
        return null;
    }

    pub fn flagsAlloc(self: *const Options, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (option_names) |spec| {
            if (spec.flag) |f| {
                if (self.get(spec.name) == true) try out.append(allocator, f);
            }
        }
        if (self.interactive) try out.append(allocator, 'i');
        return try out.toOwnedSlice(allocator);
    }
};

pub const Flow = union(enum) {
    normal,
    @"break": u32,
    @"continue": u32,
    @"return",
    exit,
    discard,
};

pub const SegmentOpt = struct { key: []u8, val: []u8 };

pub const Segment = struct {
    name: []u8,
    options: std.ArrayList(SegmentOpt) = .empty,

    pub fn deinit(self: *Segment, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.options.items) |o| {
            allocator.free(o.key);
            allocator.free(o.val);
        }
        self.options.deinit(allocator);
    }

    pub fn option(self: *const Segment, key: []const u8) ?[]const u8 {
        for (self.options.items) |o| {
            if (std.mem.eql(u8, o.key, key)) return o.val;
        }
        return null;
    }
};

pub const CustomSegment = struct {
    function: []u8,
    is_async: bool = false,
    style: []u8,
    ttl_ms: u64 = 0,
    timeout_ms: u64 = 3000,

    pub fn deinit(self: *CustomSegment, allocator: std.mem.Allocator) void {
        allocator.free(self.function);
        allocator.free(self.style);
    }
};

pub const PromptConfig = struct {
    left: std.ArrayList(Segment) = .empty,
    right: std.ArrayList(Segment) = .empty,
    transient: ?[]u8 = null,
    custom: std.StringHashMapUnmanaged(CustomSegment) = .empty,

    pub fn deinit(self: *PromptConfig, allocator: std.mem.Allocator) void {
        for (self.left.items) |*s| s.deinit(allocator);
        self.left.deinit(allocator);
        for (self.right.items) |*s| s.deinit(allocator);
        self.right.deinit(allocator);
        if (self.transient) |t| allocator.free(t);
        var it = self.custom.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        self.custom.deinit(allocator);
    }
};

pub const CompSpec = struct {
    actions: std.ArrayList([]u8) = .empty,
    wordlist: ?[]u8 = null,
    function: ?[]u8 = null,
    command: ?[]u8 = null,
    filter: ?[]u8 = null,
    prefix: []u8 = &.{},
    suffix: []u8 = &.{},
    options: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *CompSpec, allocator: std.mem.Allocator) void {
        for (self.actions.items) |s| allocator.free(s);
        self.actions.deinit(allocator);
        if (self.wordlist) |s| allocator.free(s);
        if (self.function) |s| allocator.free(s);
        if (self.command) |s| allocator.free(s);
        if (self.filter) |s| allocator.free(s);
        if (self.prefix.len > 0) allocator.free(self.prefix);
        if (self.suffix.len > 0) allocator.free(self.suffix);
        for (self.options.items) |s| allocator.free(s);
        self.options.deinit(allocator);
    }
};

/// Ref-counted arena holding a cloned `FunctionDef`, so redefining/unsetting a
/// function while it is executing stays memory-safe.
pub const FuncHandle = struct {
    gpa: std.mem.Allocator,
    refs: usize = 1,
    arena: std.heap.ArenaAllocator,
    def: ast.FunctionDef,

    pub fn create(gpa: std.mem.Allocator, src: *const ast.FunctionDef) !*FuncHandle {
        const self = try gpa.create(FuncHandle);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.refs = 1;
        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        self.def = try ast.cloneFunctionDef(self.arena.allocator(), src);
        return self;
    }

    pub fn retain(self: *FuncHandle) *FuncHandle {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *FuncHandle) void {
        self.refs -= 1;
        if (self.refs == 0) {
            const gpa = self.gpa;
            self.arena.deinit();
            gpa.destroy(self);
        }
    }
};

pub const LocalSaved = struct {
    name: []u8,
    saved: ?Var,
};

pub const LocalFrame = std.ArrayList(LocalSaved);

pub const CompOptChange = struct { on: bool, name: []u8 };

pub const VarSetError = error{
    ReadOnly,
    BadSubscript,
    InvalidOperation,
    OutOfMemory,
};

pub const Shell = struct {
    allocator: std.mem.Allocator,
    vars: std.StringHashMapUnmanaged(Var) = .empty,
    positional: std.ArrayList([]u8) = .empty,
    arg0: []u8,
    status: i32 = 0,
    opts: Options = .{},
    flow: Flow = .normal,
    exit_status: i32 = 0,
    last_bg: ?i32 = null,
    jobs: std.ArrayList(jobs_mod.Job) = .empty,
    tty_fd: i32 = -1,
    shell_pgid: i32 = 0,
    termios: ?posix.termios = null,
    current_line: []u8 = &.{},
    traps: std.AutoHashMapUnmanaged(i32, []u8) = .empty,
    subshell_traps: ?std.AutoHashMapUnmanaged(i32, []u8) = null,
    in_trap: bool = false,
    in_err_trap: bool = false,
    aliases: std.StringHashMapUnmanaged([]u8) = .empty,
    getopts_pos: usize = 0,
    getopts_optind: []u8 = &.{},
    colors: std.StringHashMapUnmanaged([]u8) = .empty,
    history: ?history_mod.History = null,
    prompt: PromptConfig = .{},
    completions: std.StringHashMapUnmanaged(CompSpec) = .empty,
    functions: std.StringHashMapUnmanaged(*FuncHandle) = .empty,
    builtins: std.StringHashMapUnmanaged(Builtin) = .empty,
    loop_depth: u32 = 0,
    func_depth: u32 = 0,
    source_depth: u32 = 0,
    errexit_off: u32 = 0,
    cmdsub_status: ?i32 = null,
    in_subshell: bool = false,
    local_frames: std.ArrayList(LocalFrame) = .empty,
    procsubst_fds: std.ArrayList(i32) = .empty,
    procsubst_pids: std.ArrayList(i32) = .empty,
    lineno: usize = 0,
    report_lines: bool = false,
    shell_pid: i32,
    /// `$SECONDS` counts from this point; assigning SECONDS moves it.
    seconds_base: i64 = 0,
    /// Directories below the current one for `pushd`/`popd`.
    dirstack: std.ArrayList([]u8) = .empty,
    glob_failed: bool = false,
    history_line: ?[]u8 = null,
    run_depth: u32 = 0,
    comp_opts: ?std.ArrayList(CompOptChange) = null,
    pending_comp_loads: std.ArrayList([]u8) = .empty,
    last_var_err: ?[]u8 = null,
    exe_path: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) !Shell {
        return .{
            .allocator = allocator,
            .arg0 = try allocator.dupe(u8, "flesh"),
            .shell_pid = sys.getpid(),
            .seconds_base = sys.realtimeSec(),
        };
    }

    pub fn deinit(self: *Shell) void {
        const a = self.allocator;
        {
            var it = self.vars.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                kv.value_ptr.deinit(a);
            }
            self.vars.deinit(a);
        }
        for (self.positional.items) |p| a.free(p);
        self.positional.deinit(a);
        for (self.dirstack.items) |d| a.free(d);
        self.dirstack.deinit(a);
        a.free(self.arg0);
        self.opts.deinit(a);
        for (self.jobs.items) |*j| j.deinit(a);
        self.jobs.deinit(a);
        if (self.current_line.len > 0) a.free(self.current_line);
        {
            var it = self.traps.valueIterator();
            while (it.next()) |v| a.free(v.*);
            self.traps.deinit(a);
        }
        self.clearSubshellTraps();
        {
            var it = self.aliases.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                a.free(kv.value_ptr.*);
            }
            self.aliases.deinit(a);
        }
        if (self.getopts_optind.len > 0) a.free(self.getopts_optind);
        {
            var it = self.colors.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                a.free(kv.value_ptr.*);
            }
            self.colors.deinit(a);
        }
        if (self.history) |*h| h.deinit();
        self.prompt.deinit(a);
        {
            var it = self.completions.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                kv.value_ptr.deinit(a);
            }
            self.completions.deinit(a);
        }
        {
            var it = self.functions.iterator();
            while (it.next()) |kv| {
                a.free(kv.key_ptr.*);
                kv.value_ptr.*.release();
            }
            self.functions.deinit(a);
        }
        self.builtins.deinit(a);
        for (self.local_frames.items) |*frame| {
            for (frame.items) |*ls| {
                a.free(ls.name);
                if (ls.saved) |*v| v.deinit(a);
            }
            frame.deinit(a);
        }
        self.local_frames.deinit(a);
        self.procsubst_fds.deinit(a);
        self.procsubst_pids.deinit(a);
        if (self.history_line) |hl| a.free(hl);
        if (self.comp_opts) |*co| {
            for (co.items) |c| a.free(c.name);
            co.deinit(a);
        }
        for (self.pending_comp_loads.items) |s| a.free(s);
        self.pending_comp_loads.deinit(a);
        if (self.last_var_err) |m| a.free(m);
        if (self.exe_path.len > 0) a.free(self.exe_path);
    }

    pub fn clearSubshellTraps(self: *Shell) void {
        if (self.subshell_traps) |*st| {
            var it = st.valueIterator();
            while (it.next()) |v| self.allocator.free(v.*);
            st.deinit(self.allocator);
            self.subshell_traps = null;
        }
    }

    pub fn setLastVarError(self: *Shell, comptime fmt: []const u8, args: anytype) void {
        if (self.last_var_err) |m| self.allocator.free(m);
        self.last_var_err = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
    }

    pub fn takeLastVarError(self: *Shell) ?[]u8 {
        const m = self.last_var_err;
        self.last_var_err = null;
        return m;
    }

    pub fn jobControl(self: *const Shell) bool {
        return self.opts.monitor and self.tty_fd >= 0 and !self.in_subshell;
    }

    pub fn setCurrentLine(self: *Shell, line: []const u8) void {
        if (self.current_line.len > 0) self.allocator.free(self.current_line);
        self.current_line = if (line.len > 0) (self.allocator.dupe(u8, line) catch &.{}) else &.{};
    }

    pub fn setArg0(self: *Shell, name: []const u8) !void {
        const dup = try self.allocator.dupe(u8, name);
        self.allocator.free(self.arg0);
        self.arg0 = dup;
    }

    /// Imports environment variables from `environ` and initializes POSIX defaults.
    pub fn initEnv(self: *Shell) !void {
        const envp = std.c.environ;
        var idx: usize = 0;
        while (envp[idx]) |entry_ptr| : (idx += 1) {
            const entry = std.mem.span(entry_ptr);
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            const k = entry[0..eq];
            const v = entry[eq + 1 ..];
            if (ast.isName(k)) {
                try self.insertRawVar(k, .{ .value = try self.allocator.dupe(u8, v), .exported = true });
            }
        }
        // IFS is never inherited.
        try self.insertRawVar("IFS", .{ .value = try self.allocator.dupe(u8, " \t\n") });
        const ps1: []const u8 = if (sys.geteuid() == 0) "# " else "$ ";
        const defaults = [_]struct { k: []const u8, v: []const u8 }{
            .{ .k = "PS1", .v = ps1 },
            .{ .k = "PS2", .v = "> " },
            .{ .k = "PS4", .v = "+ " },
            .{ .k = "OPTIND", .v = "1" },
        };
        for (defaults) |d| {
            if (!self.vars.contains(d.k) or std.mem.eql(u8, d.k, "OPTIND")) {
                try self.insertRawVar(d.k, .{ .value = try self.allocator.dupe(u8, d.v) });
            }
        }
        var ppid_buf: [24]u8 = undefined;
        const ppid_s = std.fmt.bufPrint(&ppid_buf, "{d}", .{sys.getppid()}) catch "0";
        try self.insertRawVar("PPID", .{ .value = try self.allocator.dupe(u8, ppid_s) });

        // Keep inherited PWD if it points to the same directory as ".".
        const cwd = sys.getcwdAlloc(self.allocator) catch null;
        defer if (cwd) |c| self.allocator.free(c);
        const inh = self.getVarSlice("PWD");
        const keep_inh = if (inh) |p| (p.len > 0 and p[0] == '/' and sameFile(self.allocator, p, ".")) else false;
        const pwd_val = if (keep_inh) inh.? else (cwd orelse "");
        const pwd_exp = if (self.vars.get("PWD")) |v| v.exported else false;
        try self.insertRawVar("PWD", .{ .value = try self.allocator.dupe(u8, pwd_val), .exported = pwd_exp });
    }

    fn insertRawVar(self: *Shell, name: []const u8, v: Var) !void {
        var val = v;
        errdefer val.deinit(self.allocator);
        const gop = try self.vars.getOrPut(self.allocator, name);
        if (gop.found_existing) {
            gop.value_ptr.deinit(self.allocator);
        } else {
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        gop.value_ptr.* = val;
    }

    // ---- variables & namerefs ----

    /// Resolves `declare -n` nameref chain (up to 8 hops). Returns slice valid
    /// while `self.vars` is not mutated.
    pub fn resolved(self: *const Shell, name: []const u8) []const u8 {
        var cur = name;
        var hops: usize = 0;
        while (hops < 8) : (hops += 1) {
            const v = self.vars.get(cur) orelse break;
            if (!v.nameref) break;
            const target = v.value orelse break;
            if (target.len == 0) break;
            cur = target;
        }
        return cur;
    }

    pub fn setNameref(self: *Shell, name: []const u8, target: ?[]const u8, on: bool) VarSetError!void {
        if (target) |t| {
            if (std.mem.eql(u8, t, name)) {
                self.setLastVarError("{s}: nameref variable self references not allowed", .{name});
                return error.InvalidOperation;
            }
        }
        const v = try self.getOrCreateVarRaw(name);
        if (v.readonly) {
            self.setLastVarError("{s}: is read only", .{name});
            return error.ReadOnly;
        }
        v.nameref = on;
        if (target) |t| {
            const dup = try self.allocator.dupe(u8, t);
            if (v.value) |old| self.allocator.free(old);
            v.value = dup;
            if (v.array) |*arr| {
                arr.deinit(self.allocator);
                v.array = null;
            }
        }
    }

    pub fn unsetRef(self: *Shell, name: []const u8) VarSetError!void {
        if (self.vars.get(name)) |v| {
            if (v.readonly) {
                self.setLastVarError("{s}: is read only", .{name});
                return error.ReadOnly;
            }
        }
        if (self.vars.fetchRemove(name)) |kv| {
            var val = kv.value;
            self.allocator.free(kv.key);
            val.deinit(self.allocator);
        }
    }

    pub fn varRaw(self: *const Shell, name: []const u8) ?*const Var {
        return self.vars.getPtr(name);
    }

    pub fn getVarPtr(self: *const Shell, name: []const u8) ?*const Var {
        return self.vars.getPtr(self.resolved(name));
    }

    pub fn getVarSlice(self: *const Shell, name: []const u8) ?[]const u8 {
        const v = self.vars.getPtr(self.resolved(name)) orelse return null;
        if (v.array) |*arr| {
            return switch (arr.*) {
                .indexed => |m| m.get(0),
                .assoc => |m| m.get("0"),
            };
        }
        return v.value;
    }

    pub fn getVarAlloc(self: *const Shell, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
        const s = self.getVarSlice(name) orelse return null;
        return try allocator.dupe(u8, s);
    }

    fn getOrCreateVarRaw(self: *Shell, name: []const u8) !*Var {
        const gop = try self.vars.getOrPut(self.allocator, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    fn transformValue(self: *Shell, resolved_name: []const u8, value: []const u8) VarSetError![]u8 {
        const v = self.vars.getPtr(resolved_name) orelse return try self.allocator.dupe(u8, value);
        const is_int = v.integer;
        const is_low = v.lower;
        const is_up = v.upper;

        const out: []u8 = if (is_int) blk: {
            var err_msg: ?[]u8 = null;
            const n = arith.eval(self, value, &err_msg) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                if (err_msg) |m| {
                    defer self.allocator.free(m);
                    self.setLastVarError("{s}: {s}", .{ value, m });
                }
                return error.InvalidOperation;
            };
            break :blk try std.fmt.allocPrint(self.allocator, "{d}", .{n});
        } else try self.allocator.dupe(u8, value);

        if (is_low) {
            for (out) |*c| c.* = std.ascii.toLower(c.*);
        } else if (is_up) {
            for (out) |*c| c.* = std.ascii.toUpper(c.*);
        }
        return out;
    }

    pub fn isInteger(self: *const Shell, name: []const u8) bool {
        const v = self.vars.getPtr(self.resolved(name)) orelse return false;
        return v.integer;
    }

    pub fn setAttrs(self: *Shell, name: []const u8, integer: ?bool, lower: ?bool, upper: ?bool) !void {
        const v = try self.getOrCreateVarRaw(name);
        if (integer) |i| v.integer = i;
        if (lower) |l| {
            v.lower = l;
            if (l) v.upper = false;
        }
        if (upper) |u| {
            v.upper = u;
            if (u) v.lower = false;
        }
    }

    pub fn setVar(self: *Shell, name: []const u8, value: []const u8) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);

        if (self.vars.getPtr(rname)) |v| {
            if (v.readonly) {
                self.setLastVarError("{s}: is read only", .{rname});
                return error.ReadOnly;
            }
        }
        if (std.mem.eql(u8, rname, "SECONDS")) {
            const n = std.fmt.parseInt(i64, value, 10) catch 0;
            self.seconds_base = sys.realtimeSec() - n;
        }
        const transformed = try self.transformValue(rname, value);
        errdefer self.allocator.free(transformed);

        const v = try self.getOrCreateVarRaw(rname);
        if (v.readonly) {
            self.setLastVarError("{s}: is read only", .{rname});
            return error.ReadOnly;
        }
        if (v.array) |*arr| {
            switch (arr.*) {
                .indexed => |*m| {
                    const gop = try m.getOrPut(self.allocator, 0);
                    if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = transformed;
                },
                .assoc => |*m| {
                    const gop = try m.getOrPut(self.allocator, "0");
                    if (gop.found_existing) {
                        self.allocator.free(gop.value_ptr.*);
                    } else {
                        gop.key_ptr.* = try self.allocator.dupe(u8, "0");
                    }
                    gop.value_ptr.* = transformed;
                },
            }
        } else {
            if (v.value) |old| self.allocator.free(old);
            v.value = transformed;
        }
        if (self.opts.allexport) v.exported = true;
    }

    // ---- arrays (bash) ----

    pub fn isAssoc(self: *const Shell, name: []const u8) bool {
        const v = self.vars.getPtr(self.resolved(name)) orelse return false;
        return if (v.array) |a| a == .assoc else false;
    }

    pub fn isArray(self: *const Shell, name: []const u8) bool {
        const v = self.vars.getPtr(self.resolved(name)) orelse return false;
        return v.array != null;
    }

    pub fn declareArray(self: *Shell, name: []const u8, assoc: bool) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);
        const v = try self.getOrCreateVarRaw(rname);
        if (v.readonly) {
            self.setLastVarError("{s}: is read only", .{rname});
            return error.ReadOnly;
        }
        if (v.array) |a| {
            if ((a == .assoc and assoc) or (a == .indexed and !assoc)) return;
            self.setLastVarError("{s}: cannot convert array type", .{rname});
            return error.InvalidOperation;
        }
        if (assoc) {
            if (v.value) |old| {
                self.allocator.free(old);
                v.value = null;
            }
            v.array = .{ .assoc = .empty };
        } else {
            var m: std.AutoHashMapUnmanaged(i64, []u8) = .empty;
            if (v.value) |val| {
                try m.put(self.allocator, 0, val);
                v.value = null;
            }
            v.array = .{ .indexed = m };
        }
    }

    fn maxIndexedKey(m: *const std.AutoHashMapUnmanaged(i64, []u8)) ?i64 {
        var max_k: ?i64 = null;
        var it = m.keyIterator();
        while (it.next()) |k| {
            if (max_k == null or k.* > max_k.?) max_k = k.*;
        }
        return max_k;
    }

    fn resolveIndex(m: *const std.AutoHashMapUnmanaged(i64, []u8), i: i64) i64 {
        if (i < 0) {
            if (maxIndexedKey(m)) |last| return last + 1 + i;
        }
        return i;
    }

    pub fn arrayGetAlloc(self: *const Shell, allocator: std.mem.Allocator, name: []const u8, key: []const u8) !?[]u8 {
        const v = self.vars.getPtr(self.resolved(name)) orelse return null;
        if (v.array) |*arr| {
            return switch (arr.*) {
                .assoc => |m| if (m.get(key)) |val| try allocator.dupe(u8, val) else null,
                .indexed => |*m| blk: {
                    const parsed = std.fmt.parseInt(i64, key, 10) catch return null;
                    const idx = resolveIndex(m, parsed);
                    break :blk if (m.get(idx)) |val| try allocator.dupe(u8, val) else null;
                },
            };
        }
        if (std.mem.eql(u8, key, "0")) {
            return if (v.value) |val| try allocator.dupe(u8, val) else null;
        }
        return null;
    }

    pub fn arrayValues(self: *const Shell, allocator: std.mem.Allocator, name: []const u8) ![][]u8 {
        const v = self.vars.getPtr(self.resolved(name)) orelse return try allocator.alloc([]u8, 0);
        if (v.array) |*arr| {
            switch (arr.*) {
                .indexed => |m| {
                    var entries: std.ArrayList(IndexedEntry) = .empty;
                    defer entries.deinit(allocator);
                    var it = m.iterator();
                    while (it.next()) |kv| try entries.append(allocator, .{ .key = kv.key_ptr.*, .val = kv.value_ptr.* });
                    std.mem.sort(IndexedEntry, entries.items, {}, struct {
                        fn lt(_: void, a: IndexedEntry, b: IndexedEntry) bool {
                            return a.key < b.key;
                        }
                    }.lt);
                    const out = try allocator.alloc([]u8, entries.items.len);
                    var n: usize = 0;
                    errdefer {
                        for (out[0..n]) |s| allocator.free(s);
                        allocator.free(out);
                    }
                    for (entries.items, 0..) |e, i| {
                        out[i] = try allocator.dupe(u8, e.val);
                        n += 1;
                    }
                    return out;
                },
                .assoc => |m| {
                    var entries: std.ArrayList(AssocEntry) = .empty;
                    defer entries.deinit(allocator);
                    var it = m.iterator();
                    while (it.next()) |kv| try entries.append(allocator, .{ .key = @constCast(kv.key_ptr.*), .val = kv.value_ptr.* });
                    std.mem.sort(AssocEntry, entries.items, {}, struct {
                        fn lt(_: void, a: AssocEntry, b: AssocEntry) bool {
                            return std.mem.order(u8, a.key, b.key) == .lt;
                        }
                    }.lt);
                    const out = try allocator.alloc([]u8, entries.items.len);
                    var n: usize = 0;
                    errdefer {
                        for (out[0..n]) |s| allocator.free(s);
                        allocator.free(out);
                    }
                    for (entries.items, 0..) |e, i| {
                        out[i] = try allocator.dupe(u8, e.val);
                        n += 1;
                    }
                    return out;
                },
            }
        }
        if (v.value) |val| {
            const out = try allocator.alloc([]u8, 1);
            out[0] = try allocator.dupe(u8, val);
            return out;
        }
        return try allocator.alloc([]u8, 0);
    }

    pub fn arraySliceIndexed(self: *const Shell, allocator: std.mem.Allocator, name: []const u8, offset: i64, length: ?i64) !?[][]u8 {
        const v = self.vars.getPtr(self.resolved(name)) orelse return null;
        const arr = v.array orelse return null;
        if (arr != .indexed) return null;
        const m = &arr.indexed;
        const start: i64 = if (offset < 0) blk: {
            const last = maxIndexedKey(m) orelse return try allocator.alloc([]u8, 0);
            const s = last + 1 + offset;
            if (s < 0) return try allocator.alloc([]u8, 0);
            break :blk s;
        } else offset;

        var entries: std.ArrayList(IndexedEntry) = .empty;
        defer entries.deinit(allocator);
        var it = m.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.* >= start) {
                try entries.append(allocator, .{ .key = kv.key_ptr.*, .val = kv.value_ptr.* });
            }
        }
        std.mem.sort(IndexedEntry, entries.items, {}, struct {
            fn lt(_: void, a: IndexedEntry, b: IndexedEntry) bool {
                return a.key < b.key;
            }
        }.lt);

        const limit: usize = if (length) |l| (if (l < 0) 0 else @min(@as(usize, @intCast(l)), entries.items.len)) else entries.items.len;
        const out = try allocator.alloc([]u8, limit);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |s| allocator.free(s);
            allocator.free(out);
        }
        for (entries.items[0..limit], 0..) |e, i| {
            out[i] = try allocator.dupe(u8, e.val);
            n += 1;
        }
        return out;
    }

    pub fn arrayKeys(self: *const Shell, allocator: std.mem.Allocator, name: []const u8) ![][]u8 {
        const v = self.vars.getPtr(self.resolved(name)) orelse return try allocator.alloc([]u8, 0);
        if (v.array) |*arr| {
            switch (arr.*) {
                .indexed => |m| {
                    var keys: std.ArrayList(i64) = .empty;
                    defer keys.deinit(allocator);
                    var it = m.keyIterator();
                    while (it.next()) |k| try keys.append(allocator, k.*);
                    std.mem.sort(i64, keys.items, {}, std.sort.asc(i64));
                    const out = try allocator.alloc([]u8, keys.items.len);
                    var n: usize = 0;
                    errdefer {
                        for (out[0..n]) |s| allocator.free(s);
                        allocator.free(out);
                    }
                    for (keys.items, 0..) |k, i| {
                        out[i] = try std.fmt.allocPrint(allocator, "{d}", .{k});
                        n += 1;
                    }
                    return out;
                },
                .assoc => |m| {
                    var keys: std.ArrayList([]const u8) = .empty;
                    defer keys.deinit(allocator);
                    var it = m.keyIterator();
                    while (it.next()) |k| try keys.append(allocator, k.*);
                    std.mem.sort([]const u8, keys.items, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
                    const out = try allocator.alloc([]u8, keys.items.len);
                    var n: usize = 0;
                    errdefer {
                        for (out[0..n]) |s| allocator.free(s);
                        allocator.free(out);
                    }
                    for (keys.items, 0..) |k, i| {
                        out[i] = try allocator.dupe(u8, k);
                        n += 1;
                    }
                    return out;
                },
            }
        }
        if (v.value != null) {
            const out = try allocator.alloc([]u8, 1);
            out[0] = try allocator.dupe(u8, "0");
            return out;
        }
        return try allocator.alloc([]u8, 0);
    }

    pub fn setElement(self: *Shell, name: []const u8, key: []const u8, value: []const u8, append_in: bool) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);

        const is_int = if (self.vars.getPtr(rname)) |v| v.integer else false;
        const has_tx = if (self.vars.getPtr(rname)) |v| (v.integer or v.lower or v.upper) else false;

        var eff_owned: ?[]u8 = null;
        defer if (eff_owned) |o| self.allocator.free(o);
        const eff_val: []const u8 = if (append_in and is_int) blk: {
            const prev = (try self.arrayGetAlloc(self.allocator, rname, key)) orelse try self.allocator.dupe(u8, "0");
            defer self.allocator.free(prev);
            const p = if (prev.len == 0) "0" else prev;
            eff_owned = try std.fmt.allocPrint(self.allocator, "({s})+({s})", .{ p, value });
            break :blk eff_owned.?;
        } else value;

        var tx_owned: ?[]u8 = null;
        defer if (tx_owned) |o| self.allocator.free(o);
        const final_val: []const u8 = if (has_tx) blk: {
            tx_owned = try self.transformValue(rname, eff_val);
            break :blk tx_owned.?;
        } else eff_val;

        const append = append_in and !is_int;
        const assoc = self.isAssoc(rname);
        try self.declareArray(rname, assoc);

        const v = self.vars.getPtr(rname).?;
        switch (v.array.?) {
            .assoc => |*m| {
                const gop = try m.getOrPut(self.allocator, key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.allocator.dupe(u8, key);
                    gop.value_ptr.* = try self.allocator.dupe(u8, final_val);
                } else if (append) {
                    const combined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ gop.value_ptr.*, final_val });
                    self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = combined;
                } else {
                    const dup = try self.allocator.dupe(u8, final_val);
                    self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = dup;
                }
            },
            .indexed => |*m| {
                const parsed = std.fmt.parseInt(i64, key, 10) catch {
                    self.setLastVarError("{s}: bad array subscript", .{key});
                    return error.BadSubscript;
                };
                const idx = resolveIndex(m, parsed);
                if (idx < 0) {
                    self.setLastVarError("{s}[{s}]: bad array subscript", .{ rname, key });
                    return error.BadSubscript;
                }
                const gop = try m.getOrPut(self.allocator, idx);
                if (!gop.found_existing) {
                    gop.value_ptr.* = try self.allocator.dupe(u8, final_val);
                } else if (append) {
                    const combined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ gop.value_ptr.*, final_val });
                    self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = combined;
                } else {
                    const dup = try self.allocator.dupe(u8, final_val);
                    self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = dup;
                }
            },
        }
    }

    pub const ArrayInitItem = struct { key: ?[]const u8, val: []const u8 };

    pub fn setArray(self: *Shell, name: []const u8, items: []const ArrayInitItem, append: bool) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);
        const assoc = self.isAssoc(rname);

        if (!append) {
            if (self.vars.getPtr(rname)) |v| {
                if (v.readonly) {
                    self.setLastVarError("{s}: is read only", .{rname});
                    return error.ReadOnly;
                }
            }
            const v = try self.getOrCreateVarRaw(rname);
            if (v.value) |old| {
                self.allocator.free(old);
                v.value = null;
            }
            if (v.array) |*old_arr| old_arr.deinit(self.allocator);
            v.array = if (assoc) .{ .assoc = .empty } else .{ .indexed = .empty };
        } else {
            try self.declareArray(rname, assoc);
        }

        var next_idx: i64 = 0;
        if (self.vars.getPtr(rname)) |v| {
            if (v.array) |*arr| {
                if (arr.* == .indexed) {
                    if (maxIndexedKey(&arr.indexed)) |last| next_idx = last + 1;
                }
            }
        }

        var kbuf: [32]u8 = undefined;
        for (items) |it| {
            const key_slice: []const u8 = if (it.key) |k| blk: {
                if (std.fmt.parseInt(i64, k, 10)) |i| {
                    next_idx = i + 1;
                } else |_| {}
                break :blk k;
            } else blk: {
                const s = std.fmt.bufPrint(&kbuf, "{d}", .{next_idx}) catch unreachable;
                next_idx += 1;
                break :blk s;
            };
            try self.setElement(rname, key_slice, it.val, false);
        }
    }

    pub fn unsetElement(self: *Shell, name: []const u8, key: []const u8) void {
        const v = self.vars.getPtr(self.resolved(name)) orelse return;
        if (v.array) |*arr| {
            switch (arr.*) {
                .assoc => |*m| {
                    if (m.fetchRemove(key)) |kv| {
                        self.allocator.free(kv.key);
                        self.allocator.free(kv.value);
                    }
                },
                .indexed => |*m| {
                    if (std.fmt.parseInt(i64, key, 10)) |parsed| {
                        const idx = resolveIndex(m, parsed);
                        if (m.fetchRemove(idx)) |kv| self.allocator.free(kv.value);
                    } else |_| {}
                },
            }
        }
    }

    // ---- local scopes ----

    pub fn makeLocal(self: *Shell, name: []const u8) VarSetError!void {
        if (self.local_frames.items.len == 0) {
            self.setLastVarError("local: can only be used in a function", .{});
            return error.InvalidOperation;
        }
        const frame = &self.local_frames.items[self.local_frames.items.len - 1];
        for (frame.items) |ls| {
            if (std.mem.eql(u8, ls.name, name)) return;
        }
        const saved: ?Var = if (self.vars.getPtr(name)) |v| try v.clone(self.allocator) else null;
        const was_exported = if (self.vars.getPtr(name)) |v| v.exported else false;
        try frame.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, name),
            .saved = saved,
        });
        if (self.vars.fetchRemove(name)) |kv| {
            var val = kv.value;
            self.allocator.free(kv.key);
            val.deinit(self.allocator);
        }
        if (was_exported) try self.exportVar(name);
    }

    pub fn inFunction(self: *const Shell) bool {
        return self.local_frames.items.len > 0;
    }

    pub fn unsetScoped(self: *Shell, name: []const u8) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);

        const last = self.local_frames.items.len;
        var holder: ?usize = null;
        var fi = last;
        while (fi > 0) {
            fi -= 1;
            for (self.local_frames.items[fi].items) |ls| {
                if (std.mem.eql(u8, ls.name, rname)) {
                    holder = fi;
                    break;
                }
            }
            if (holder != null) break;
        }
        if (holder) |h| {
            if (h + 1 < last) {
                if (self.vars.getPtr(rname)) |v| {
                    if (v.readonly) {
                        self.setLastVarError("{s}: is read only", .{rname});
                        return error.ReadOnly;
                    }
                }
                const frame = &self.local_frames.items[h];
                for (frame.items, 0..) |ls, k| {
                    if (std.mem.eql(u8, ls.name, rname)) {
                        const removed = frame.orderedRemove(k);
                        defer self.allocator.free(removed.name);
                        try self.restoreVar(removed.name, removed.saved);
                        return;
                    }
                }
            }
        }
        try self.unsetVar(rname);
    }

    pub fn unsetVar(self: *Shell, name: []const u8) VarSetError!void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);
        if (self.vars.getPtr(rname)) |v| {
            if (v.readonly) {
                self.setLastVarError("{s}: is read only", .{rname});
                return error.ReadOnly;
            }
        }
        if (self.vars.fetchRemove(rname)) |kv| {
            var val = kv.value;
            self.allocator.free(kv.key);
            val.deinit(self.allocator);
        }
    }

    pub fn exportVar(self: *Shell, name: []const u8) !void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);
        const v = try self.getOrCreateVarRaw(rname);
        v.exported = true;
    }

    pub fn unexportVar(self: *Shell, name: []const u8) void {
        if (self.vars.getPtr(self.resolved(name))) |v| v.exported = false;
    }

    pub fn setReadonly(self: *Shell, name: []const u8) !void {
        const rname = try self.allocator.dupe(u8, self.resolved(name));
        defer self.allocator.free(rname);
        const v = try self.getOrCreateVarRaw(rname);
        v.readonly = true;
    }

    pub fn clearReadonly(self: *Shell, name: []const u8) void {
        if (self.vars.getPtr(self.resolved(name))) |v| v.readonly = false;
    }

    pub fn varsSnapshot(self: *const Shell, name: []const u8) !?Var {
        const v = self.vars.getPtr(self.resolved(name)) orelse return null;
        return try v.clone(self.allocator);
    }

    pub fn restoreVar(self: *Shell, name: []const u8, saved: ?Var) !void {
        if (saved) |v| {
            try self.insertRawVar(name, v);
        } else {
            if (self.vars.fetchRemove(name)) |kv| {
                var old = kv.value;
                self.allocator.free(kv.key);
                old.deinit(self.allocator);
            }
        }
    }

    pub const VarPair = struct { name: []const u8, @"var": *const Var };

    pub fn varsSorted(self: *const Shell, allocator: std.mem.Allocator) ![]VarPair {
        var list: std.ArrayList(VarPair) = .empty;
        errdefer list.deinit(allocator);
        var it = self.vars.iterator();
        while (it.next()) |kv| {
            try list.append(allocator, .{ .name = kv.key_ptr.*, .@"var" = kv.value_ptr });
        }
        std.mem.sort(VarPair, list.items, {}, struct {
            fn lt(_: void, a: VarPair, b: VarPair) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);
        return try list.toOwnedSlice(allocator);
    }

    pub const EnvAssign = struct { k: []const u8, v: []const u8 };

    pub fn buildEnvironment(self: *const Shell, allocator: std.mem.Allocator, extra: []const EnvAssign) ![][]u8 {
        var map: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer map.deinit(allocator);
        var it = self.vars.iterator();
        while (it.next()) |kv| {
            const v = kv.value_ptr;
            if (v.exported and v.array == null) {
                if (v.value) |val| {
                    try map.put(allocator, kv.key_ptr.*, val);
                }
            }
        }
        for (extra) |e| try map.put(allocator, e.k, e.v);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }
        var mit = map.iterator();
        while (mit.next()) |kv| {
            try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }));
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn ifsSlice(self: *const Shell) []const u8 {
        return self.getVarSlice("IFS") orelse " \t\n";
    }

    // ---- builtins & functions ----

    pub fn registerBuiltin(self: *Shell, name: []const u8, run: BuiltinFn, special: bool) !void {
        try self.builtins.put(self.allocator, name, .{ .run = run, .special = special });
    }

    pub fn getBuiltin(self: *const Shell, name: []const u8) ?Builtin {
        if (std.mem.eql(u8, name, "local") and !self.opts.local) return null;
        if (std.mem.eql(u8, name, "source") and !self.opts.source) return null;
        if ((std.mem.eql(u8, name, "declare") or std.mem.eql(u8, name, "typeset")) and
            !(self.opts.arrays or self.opts.assoc or self.opts.local)) return null;
        return self.builtins.get(name);
    }

    pub fn hasFunction(self: *const Shell, name: []const u8) bool {
        return self.functions.contains(name);
    }

    pub fn defineFunction(self: *Shell, f: *const ast.FunctionDef) !void {
        const handle = try FuncHandle.create(self.allocator, f);
        errdefer handle.release();
        const gop = try self.functions.getOrPut(self.allocator, f.name);
        if (gop.found_existing) {
            gop.value_ptr.*.release();
        } else {
            gop.key_ptr.* = try self.allocator.dupe(u8, f.name);
        }
        gop.value_ptr.* = handle;
    }

    pub fn unsetFunction(self: *Shell, name: []const u8) void {
        if (self.functions.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            kv.value.release();
        }
    }

    pub fn setAlias(self: *Shell, name: []const u8, val: []const u8) !void {
        const dup = try self.allocator.dupe(u8, val);
        const gop = try self.aliases.getOrPut(self.allocator, name);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        gop.value_ptr.* = dup;
    }

    pub fn unsetAlias(self: *Shell, name: []const u8) bool {
        if (self.aliases.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
            return true;
        }
        return false;
    }

    // ---- locale & output ----

    pub fn isCLocale(self: *const Shell) bool {
        const loc = blk: {
            if (self.getVarSlice("LC_ALL")) |v| if (v.len > 0) break :blk v;
            if (self.getVarSlice("LC_CTYPE")) |v| if (v.len > 0) break :blk v;
            if (self.getVarSlice("LANG")) |v| if (v.len > 0) break :blk v;
            break :blk null;
        } orelse return false;
        return std.mem.eql(u8, loc, "C") or std.mem.eql(u8, loc, "POSIX");
    }

    pub fn writeOut(self: *const Shell, s: []const u8) bool {
        _ = self;
        sys.writeAll(1, s) catch return false;
        return true;
    }

    pub fn errPrint(self: *const Shell, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        self.errMsg(msg);
    }

    pub fn errMsg(self: *const Shell, msg: []const u8) void {
        const full = if (self.report_lines and self.lineno > 0)
            std.fmt.allocPrint(self.allocator, "flesh: line {d}: {s}\n", .{ self.lineno, msg }) catch return
        else
            std.fmt.allocPrint(self.allocator, "flesh: {s}\n", .{msg}) catch return;
        defer self.allocator.free(full);
        sys.writeAll(2, full) catch {};
    }

    pub fn finalStatus(self: *const Shell) i32 {
        return if (self.flow == .exit) self.exit_status else self.status;
    }

    pub fn findInPath(self: *const Shell, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            return try allocator.dupe(u8, name);
        }
        const path = self.getVarSlice("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
        var it = std.mem.splitScalar(u8, path, ':');
        while (it.next()) |dir_raw| {
            const dir = if (dir_raw.len == 0) "." else dir_raw;
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
            if (sys.isExecutable(allocator, full)) return full;
            allocator.free(full);
        }
        return null;
    }

    // ---- running source text ----

    pub fn runSource(self: *Shell, src: []const u8) i32 {
        self.run_depth += 1;
        const st = self.runSourceInner(src);
        self.run_depth -= 1;
        return st;
    }

    fn runSourceInner(self: *Shell, src: []const u8) i32 {
        var parse_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer parse_arena.deinit();

        var p = parser.Parser.init(self.allocator, parse_arena.allocator(), src) catch return 2;
        defer p.deinit();

        var ran = false;
        var syntax_err = false;
        while (true) {
            p.setAliases(&self.aliases);
            p.setFeatures(self.opts.features());
            const maybe_prog = p.nextCommand() catch |e| {
                if (e == error.SyntaxError) {
                    syntax_err = true;
                    self.lineno = p.lineOf(p.diag.pos);
                    self.errPrint("syntax error: {s}", .{p.diag.message});
                    self.status = 2;
                    if (!self.opts.interactive) {
                        self.exit_status = 2;
                        self.flow = .exit;
                    }
                }
                break;
            };
            const prog = maybe_prog orelse break;
            if (self.opts.noexec and !self.opts.interactive) continue;
            ran = true;
            _ = exec_mod.runProgram(self, prog);
            if (self.flow == .discard and self.run_depth == 1 and self.func_depth == 0) {
                self.flow = .normal;
            }
            if (self.flow != .normal) break;
        }
        if (!ran and !syntax_err) {
            self.status = 0;
        }
        return self.status;
    }

    pub fn expandPrompt(self: *Shell, allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var quoted: std.ArrayList(u8) = .empty;
        defer quoted.deinit(allocator);
        try quoted.appendSlice(allocator, ": \"");
        for (raw) |c| {
            if (c == '\\' or c == '"' or c == '`') try quoted.append(allocator, '\\');
            try quoted.append(allocator, c);
        }
        try quoted.append(allocator, '"');

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var p = parser.Parser.init(allocator, arena.allocator(), quoted.items) catch return try allocator.dupe(u8, raw);
        defer p.deinit();
        const prog = p.parseAll() catch return try allocator.dupe(u8, raw);
        if (prog.items.len == 0 or prog.items[0].and_or.first.commands.len == 0) return try allocator.dupe(u8, raw);
        const cmd = prog.items[0].and_or.first.commands[0];
        if (cmd != .simple or cmd.simple.words.len < 2) return try allocator.dupe(u8, raw);
        const saved_status = self.status;
        var exp_err: ?[]u8 = null;
        const res = expand_mod.expandString(self, allocator, cmd.simple.words[1], &exp_err) catch {
            if (exp_err) |m| allocator.free(m);
            self.status = saved_status;
            return try allocator.dupe(u8, raw);
        };
        self.status = saved_status;
        return res;
    }

    pub fn enterChild(self: *Shell) void {
        if (self.opts.interactive) {
            sys.defaultSignal(@backingInt(std.c.SIG.INT));
            sys.defaultSignal(@backingInt(std.c.SIG.QUIT));
            sys.defaultSignal(@backingInt(std.c.SIG.TERM));
        }
        traps_mod.resetTrapsForChild(self);
        self.in_subshell = true;
        self.opts.interactive = false;
        self.jobs.clearRetainingCapacity();
        self.procsubst_fds.clearRetainingCapacity();
        self.procsubst_pids.clearRetainingCapacity();
    }

    pub fn exitChild(self: *Shell) noreturn {
        traps_mod.runExitTrap(self);
        const st = if (self.flow == .exit) self.exit_status else self.status;
        sys.exitNow(st);
    }
};

fn sameFile(allocator: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    const sa = sys.statPath(allocator, a) orelse return false;
    const sb = sys.statPath(allocator, b) orelse return false;
    return sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor and sa.ino == sb.ino;
}
