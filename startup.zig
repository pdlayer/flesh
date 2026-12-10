//! Startup files: /etc/profile, ~/.profile, $ENV, ~/.fleshrc, bash-completion.

const std = @import("std");
const sys = @import("sys.zig");
const shell_mod = @import("shell.zig");
const vars_cmd = @import("builtins/vars.zig");
const Shell = shell_mod.Shell;

const template =
    \\# ~/.fleshrc - read by every interactive flesh (not by scripts or `sh`).
    \\# It is an ordinary shell script: conditions, functions and variables work.
    \\# Uncomment what you want.
    \\
    \\# Colour the command line while typing.
    \\# set -o highlight
    \\
    \\# Show in grey how a command could continue, from your history.
    \\# Right arrow or End takes it, Alt+F takes one word.
    \\# set -o suggest
    \\
    \\# Typing a directory path alone changes into it (`cd -- dir`).
    \\# set -o autocd
    \\
    \\# Colours: command error keyword operator redirect string variable
    \\# substitution comment path argument assignment suggest.
    \\# Styles: red, brightred, #rrggbb, 0-255, bg=blue, bold, underline...
    \\# color command green
    \\# color error red,bold
    \\# color suggest brightblack
    \\
    \\# Prompt: \u user, \h host, \w directory, \$ is # for root, \e escape.
    \\# PS1='\e[32m\u@\h\e[0m \w \$ '
    \\
    \\# Or build the prompt from segments (this replaces PS1):
    \\# cwd user host char status duration jobs time git venv.
    \\# Options after a colon: cwd:depth=3, duration:min=2s, git:dirty,
    \\# time:seconds, any:color=STYLE.
    \\# prompt left cwd git:dirty char
    \\# prompt right status duration jobs
    \\# Shrink old prompts to "$ " once a command runs.
    \\# prompt transient on
    \\# Your own segment: the output of a function. --async runs it in the
    \\# background so a slow command never delays the prompt.
    \\# k8s() { kubectl config current-context 2>/dev/null; }
    \\# prompt segment k8s k8s --async --color cyan
    \\
    \\# Keep history in a plain text file instead of flesh's own log.
    \\# HISTFILE=~/.flesh_history
    \\
    \\# alias ll='ls -l'
    \\
;

const bash_completion_paths = [_][]const u8{
    "/usr/share/bash-completion/bash_completion",
    "/usr/local/share/bash-completion/bash_completion",
    "/opt/homebrew/share/bash-completion/bash_completion",
    "/etc/bash_completion",
};

fn sourceFile(sh: *Shell, path: []const u8) void {
    if (!sys.isFile(sh.allocator, path)) return;
    const q = vars_cmd.shellQuote(sh.allocator, path) catch return;
    defer sh.allocator.free(q);
    const cmd = std.fmt.allocPrint(sh.allocator, ". {s}", .{q}) catch return;
    defer sh.allocator.free(cmd);
    _ = sh.runSource(cmd);
    sh.flow = .normal;
}

pub fn run(sh: *Shell, login: bool, norc: bool, rcfile: ?[]const u8) void {
    if (login) {
        sourceFile(sh, "/etc/profile");
        if (sh.getVarSlice("HOME")) |h| {
            if (h.len > 0) {
                const p = std.fmt.allocPrint(sh.allocator, "{s}/.profile", .{h}) catch null;
                if (p) |prof| {
                    defer sh.allocator.free(prof);
                    sourceFile(sh, prof);
                }
            }
        }
    }
    if (!sh.opts.interactive) return;

    if (sh.getVarSlice("ENV")) |env_raw| {
        if (env_raw.len > 0) {
            const expanded = sh.expandPrompt(sh.allocator, env_raw) catch null;
            if (expanded) |p| {
                defer sh.allocator.free(p);
                sourceFile(sh, p);
            }
        }
    }
    if (sh.opts.posix) return;

    if (rcfile) |p| {
        sh.opts.bashcomp = true;
        sourceFile(sh, p);
        loadBashCompletion(sh);
        return;
    }
    if (norc) return;

    const home = sh.getVarSlice("HOME") orelse return;
    if (home.len == 0) return;
    const rc = std.fmt.allocPrint(sh.allocator, "{s}/.fleshrc", .{home}) catch return;
    defer sh.allocator.free(rc);

    if (sys.statPath(sh.allocator, rc) == null) {
        if (sys.openPath(sh.allocator, rc, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true })) |fd| {
            defer sys.close(fd);
            sys.writeAll(fd, template) catch {};
        } else |_| {}
    }
    sh.opts.bashcomp = true;
    sourceFile(sh, rc);
    loadBashCompletion(sh);
}

fn loadBashCompletion(sh: *Shell) void {
    if (!sh.opts.bashcomp or sh.opts.get("bash") != true) return;
    if (sh.functions.contains("_comp_initialize") or sh.functions.contains("_init_completion")) return;

    const custom = sh.getVarSlice("BASH_COMPLETION_PATH");
    if (custom != null and custom.?.len > 0) {
        const st = sh.status;
        sourceFile(sh, custom.?);
        sh.status = st;
        return;
    }
    for (bash_completion_paths) |p| {
        if (sys.isFile(sh.allocator, p)) {
            const st = sh.status;
            sourceFile(sh, p);
            sh.status = st;
            return;
        }
    }
}
