//! Builtin registry and shared helpers.

const std = @import("std");
const shell_mod = @import("../shell.zig");
const Shell = shell_mod.Shell;
const BuiltinFn = shell_mod.BuiltinFn;

pub const control = @import("control.zig");
pub const vars = @import("vars.zig");
pub const declare = @import("declare.zig");
pub const opts = @import("opts.zig");
pub const fs = @import("fs.zig");
pub const test_cmd = @import("test.zig");
pub const jobs = @import("jobs.zig");
pub const trap = @import("trap.zig");
pub const misc = @import("misc.zig");
pub const io = @import("io.zig");
pub const complete_cmd = @import("complete.zig");
pub const color_cmd = @import("color.zig");
pub const prompt_cmd = @import("prompt.zig");
pub const history_cmd = @import("history.zig");

const Entry = struct { name: []const u8, run: BuiltinFn };

const special_builtins = [_]Entry{
    .{ .name = ":", .run = control.colon },
    .{ .name = "break", .run = control.breakCmd },
    .{ .name = "continue", .run = control.continueCmd },
    .{ .name = ".", .run = control.dot },
    .{ .name = "eval", .run = control.eval },
    .{ .name = "exec", .run = control.exec },
    .{ .name = "exit", .run = control.exit },
    .{ .name = "export", .run = vars.exportCmd },
    .{ .name = "readonly", .run = vars.readonly },
    .{ .name = "return", .run = control.returnCmd },
    .{ .name = "set", .run = vars.set },
    .{ .name = "shift", .run = vars.shift },
    .{ .name = "times", .run = misc.times },
    .{ .name = "trap", .run = trap.trap },
    .{ .name = "unset", .run = vars.unset },
};

const regular_builtins = [_]Entry{
    .{ .name = "true", .run = control.trueCmd },
    .{ .name = "false", .run = control.falseCmd },
    .{ .name = "echo", .run = io.echo },
    .{ .name = "printf", .run = io.printf },
    .{ .name = "read", .run = io.read },
    .{ .name = "cd", .run = fs.cd },
    .{ .name = "pushd", .run = fs.pushd },
    .{ .name = "popd", .run = fs.popd },
    .{ .name = "dirs", .run = fs.dirs },
    .{ .name = "pwd", .run = fs.pwd },
    .{ .name = "umask", .run = fs.umask },
    .{ .name = "test", .run = test_cmd.testCmd },
    .{ .name = "[", .run = test_cmd.bracket },
    .{ .name = "type", .run = misc.typeCmd },
    .{ .name = "help", .run = misc.helpCmd },
    .{ .name = "command", .run = misc.command },
    .{ .name = "wait", .run = jobs.wait },
    .{ .name = "disown", .run = jobs.disown },
    .{ .name = "suspend", .run = jobs.suspendCmd },
    .{ .name = "jobs", .run = jobs.jobs },
    .{ .name = "fg", .run = jobs.fg },
    .{ .name = "bg", .run = jobs.bg },
    .{ .name = "kill", .run = jobs.kill },
    .{ .name = "getopts", .run = opts.getopts },
    .{ .name = "alias", .run = opts.alias },
    .{ .name = "unalias", .run = opts.unalias },
    .{ .name = "local", .run = declare.local },
    .{ .name = "declare", .run = declare.declare },
    .{ .name = "typeset", .run = declare.declare },
    .{ .name = "source", .run = control.dot },
    .{ .name = "shopt", .run = opts.shopt },
    .{ .name = "mapfile", .run = io.mapfile },
    .{ .name = "readarray", .run = io.mapfile },
    .{ .name = "complete", .run = complete_cmd.complete },
    .{ .name = "compgen", .run = complete_cmd.compgen },
    .{ .name = "compopt", .run = complete_cmd.compopt },
    .{ .name = "color", .run = color_cmd.color },
    .{ .name = "prompt", .run = prompt_cmd.prompt },
    .{ .name = "history", .run = history_cmd.history },
    .{ .name = "fc", .run = history_cmd.fc },
};

pub fn register(sh: *Shell) !void {
    for (special_builtins) |e| try sh.registerBuiltin(e.name, e.run, true);
    for (regular_builtins) |e| try sh.registerBuiltin(e.name, e.run, false);
}

pub fn usage(sh: *const Shell, name: []const u8, msg: []const u8) i32 {
    sh.errPrint("{s}: {s}", .{ name, msg });
    return 2;
}
