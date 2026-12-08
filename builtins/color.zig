//! `color` builtin for syntax highlighting styles.

const std = @import("std");
const style = @import("../style.zig");
const shell_mod = @import("../shell.zig");
const vars_cmd = @import("vars.zig");
const Shell = shell_mod.Shell;

pub fn color(sh: *Shell, args: []const []const u8) i32 {
    if (args.len == 1) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(sh.allocator);
        for (style.role_names) |spec| {
            const cur = sh.colors.get(spec.name) orelse spec.default;
            const q = vars_cmd.shellQuote(sh.allocator, cur) catch continue;
            defer sh.allocator.free(q);
            const line = std.fmt.allocPrint(sh.allocator, "color {s} {s}\n", .{ spec.name, q }) catch continue;
            defer sh.allocator.free(line);
            out.appendSlice(sh.allocator, line) catch {};
        }
        _ = sh.writeOut(out.items);
        return 0;
    }
    if (std.mem.eql(u8, args[1], "-r")) {
        for (args[2..]) |name| {
            if (sh.colors.fetchRemove(name)) |kv| {
                sh.allocator.free(kv.key);
                sh.allocator.free(kv.value);
            }
        }
        return 0;
    }
    var found: ?style.RoleSpec = null;
    for (style.role_names) |spec| {
        if (std.mem.eql(u8, spec.name, args[1])) {
            found = spec;
            break;
        }
    }
    const role_spec = found orelse {
        sh.errPrint("color: {s}: unknown role", .{args[1]});
        return 2;
    };
    if (args.len == 2) {
        const cur = sh.colors.get(role_spec.name) orelse role_spec.default;
        const q = vars_cmd.shellQuote(sh.allocator, cur) catch return 1;
        defer sh.allocator.free(q);
        const line = std.fmt.allocPrint(sh.allocator, "color {s} {s}\n", .{ role_spec.name, q }) catch return 1;
        defer sh.allocator.free(line);
        _ = sh.writeOut(line);
        return 0;
    }
    var spec_buf: std.ArrayList(u8) = .empty;
    defer spec_buf.deinit(sh.allocator);
    for (args[2..], 0..) |p, idx| {
        if (idx > 0) spec_buf.append(sh.allocator, ',') catch return 1;
        spec_buf.appendSlice(sh.allocator, p) catch return 1;
    }
    const parsed = style.parseStyle(sh.allocator, spec_buf.items) catch {
        sh.errPrint("color: {s}: invalid style", .{spec_buf.items});
        return 2;
    };
    sh.allocator.free(parsed);

    const val = sh.allocator.dupe(u8, spec_buf.items) catch return 1;
    const gop = sh.colors.getOrPut(sh.allocator, role_spec.name) catch {
        sh.allocator.free(val);
        return 1;
    };
    if (gop.found_existing) {
        sh.allocator.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = sh.allocator.dupe(u8, role_spec.name) catch return 1;
    }
    gop.value_ptr.* = val;
    return 0;
}
