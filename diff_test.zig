const std = @import("std");
const diff_options = @import("diff_options");

const RunOutput = struct {
    stdout: []u8,
    code: i32,

    fn deinit(self: RunOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
    }
};

fn runShell(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
) !RunOutput {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();
    try env_map.put("LC_ALL", "C");

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer out_aw.deinit();

    var read_buf: [8192]u8 = undefined;
    if (child.stdout) |out_file| {
        var r = out_file.readerStreaming(io, &read_buf);
        _ = try r.interface.streamRemaining(&out_aw.writer);
    }

    const term = try child.wait(io);
    const code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        else => -1,
    };
    return .{
        .stdout = try out_aw.toOwnedSlice(),
        .code = code,
    };
}

fn findShell(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?[]u8 {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();

    if (env_map.get("PATH")) |path_val| {
        var it = std.mem.splitScalar(u8, path_val, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const cand = try std.fs.path.join(allocator, &.{ dir, name });
            if (std.Io.Dir.cwd().access(io, cand, .{ .execute = true })) |_| {
                return cand;
            } else |_| {
                allocator.free(cand);
            }
        }
    }

    const fallbacks = [_][]const u8{ "/usr/local/bin", "/usr/bin", "/bin" };
    for (fallbacks) |dir| {
        const cand = try std.fs.path.join(allocator, &.{ dir, name });
        if (std.Io.Dir.cwd().access(io, cand, .{ .execute = true })) |_| {
            return cand;
        } else |_| {
            allocator.free(cand);
        }
    }
    return null;
}

fn findTestDir(io: std.Io, subdir: []const u8) ?[]const u8 {
    const candidates = [_][]const u8{
        "tests",
    };
    for (candidates) |base| {
        var buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ base, subdir }) catch continue;
        if (std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |d| {
            var dir = d;
            dir.close(io);
            return base;
        } else |_| {}
    }
    return null;
}

fn collectScripts(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![][]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const full = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        try list.append(allocator, full);
    }

    std.mem.sort([]u8, list.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    return try list.toOwnedSlice(allocator);
}

fn runDiffSuite(
    allocator: std.mem.Allocator,
    io: std.Io,
    ref_name: []const u8,
    subdir: []const u8,
    flesh_flags: []const []const u8,
) !void {
    const ref_path = (try findShell(allocator, io, ref_name)) orelse {
        std.debug.print("{s} not installed, skipping differential tests\n", .{ref_name});
        return;
    };
    defer allocator.free(ref_path);

    const base = findTestDir(io, subdir) orelse return error.TestDirNotFound;
    const dir_path = try std.fs.path.join(allocator, &.{ base, subdir });
    defer allocator.free(dir_path);

    const scripts = try collectScripts(allocator, io, dir_path);
    defer {
        for (scripts) |s| allocator.free(s);
        allocator.free(scripts);
    }

    var failures: usize = 0;
    for (scripts) |script| {
        const expected = try runShell(allocator, io, &.{ ref_path, script });
        defer expected.deinit(allocator);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, diff_options.flesh_bin);
        for (flesh_flags) |flag| try argv.append(allocator, flag);
        try argv.append(allocator, script);

        const got = try runShell(allocator, io, argv.items);
        defer got.deinit(allocator);

        if (expected.code != got.code or !std.mem.eql(u8, expected.stdout, got.stdout)) {
            failures += 1;
            std.debug.print(
                "\nDIFF FAIL: {s}\n--- {s} (status {d})\n{s}--- flesh (status {d})\n{s}\n",
                .{ script, ref_name, expected.code, expected.stdout, got.code, got.stdout },
            );
        }
    }

    if (failures > 0) {
        std.debug.print("{d} of {d} scripts differ from {s}\n", .{ failures, scripts.len, ref_name });
        return error.DifferentialTestFailed;
    }
}

test "scripts match dash" {
    try runDiffSuite(std.testing.allocator, std.testing.io, "dash", "scripts", &.{});
}

test "bash scripts match bash" {
    try runDiffSuite(std.testing.allocator, std.testing.io, "bash", "bash", &.{"--bash"});
}

test "new command-line flags and help" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    {
        const out = try runShell(allocator, io, &.{ diff_options.flesh_bin, "--norc", "-c", "echo ok" });
        defer out.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), out.code);
        try std.testing.expectEqualStrings("ok\n", out.stdout);
    }
    {
        const out = try runShell(allocator, io, &.{ diff_options.flesh_bin, "--rcfile", "/nonexistent", "-c", "echo ok" });
        defer out.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), out.code);
        try std.testing.expectEqualStrings("ok\n", out.stdout);
    }
    {
        const out = try runShell(allocator, io, &.{ diff_options.flesh_bin, "-c", "help cd" });
        defer out.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), out.code);
        try std.testing.expect(std.mem.indexOf(u8, out.stdout, "change the current directory") != null);
    }
    {
        const out = try runShell(allocator, io, &.{ diff_options.flesh_bin, "--bash", "-c", "exec {fd}>/dev/null; [[ $fd -ge 10 ]] && echo fd" });
        defer out.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), out.code);
        try std.testing.expectEqualStrings("fd\n", out.stdout);
    }
}

test "autocd changes directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const opts = [_][]const u8{ "set -o autocd", "shopt -s autocd" };
    for (opts) |opt| {
        const cmd = try std.fmt.allocPrint(allocator, "{s}; /tmp; pwd", .{opt});
        defer allocator.free(cmd);
        const out = try runShell(allocator, io, &.{ diff_options.flesh_bin, "-c", cmd });
        defer out.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), out.code);
        try std.testing.expectEqualStrings("/tmp", std.mem.trim(u8, out.stdout, " \t\r\n"));
    }
}
