const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", "2.4.1");

    const root_module = createModule(b, target, optimize, build_options);
    const exe = b.addExecutable(.{
        .name = "flesh",
        .root_module = root_module,
    });
    if (target.result.ofmt == .elf) {
        exe.pie = true;
        exe.link_z_relro = true;
        exe.link_z_lazy = false;
    }
    b.installArtifact(exe);
    b.installFile("flesh.1", "share/man/man1/flesh.1");
    b.installFile("flesh.5", "share/man/man5/flesh.5");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Run flesh").dependOn(&run_cmd.step);

    const test_module = createModule(b, target, optimize, build_options);
    const tests = b.addTest(.{
        .name = "flesh-test",
        .root_module = test_module,
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

    const install_tests = b.addInstallArtifact(tests, .{});
    b.step("test-bin", "Build unit test binary without running").dependOn(&install_tests.step);

    const check_module = createModule(b, target, optimize, build_options);
    const check_exe = b.addExecutable(.{
        .name = "flesh",
        .root_module = check_module,
    });
    b.step("check", "Check if flesh compiles").dependOn(&check_exe.step);

    const diff_options = b.addOptions();
    diff_options.addOption([]const u8, "flesh_bin", "zig-out/bin/flesh");

    const diff_module = b.createModule(.{
        .root_source_file = b.path("diff_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    diff_module.addOptions("diff_options", diff_options);
    const diff_tests = b.addTest(.{
        .name = "flesh-diff-test",
        .root_module = diff_module,
    });
    const run_diff_tests = b.addRunArtifact(diff_tests);
    run_diff_tests.step.dependOn(b.getInstallStep());
    b.step("diff-test", "Run differential tests against dash and bash").dependOn(&run_diff_tests.step);

    // The interactive editor is the only code path that puts the terminal in
    // raw mode, so it is the only place where a libc/kernel termios ABI
    // mismatch can crash the shell. Unit and differential tests never touch
    // it; this drives a real PTY and is what catches such regressions.
    const smoke = b.addSystemCommand(&.{"python3"});
    smoke.addFileArg(b.path("tests/pty_smoke.py"));
    smoke.addArtifactArg(exe);
    const smoke_step = b.step("smoke-test", "Run the interactive PTY smoke tests");
    smoke_step.dependOn(&smoke.step);
    const prompt_smoke = b.addSystemCommand(&.{"python3"});
    prompt_smoke.addFileArg(b.path("tests/pty_prompt.py"));
    prompt_smoke.addArtifactArg(exe);
    smoke_step.dependOn(&prompt_smoke.step);
    const complete_smoke = b.addSystemCommand(&.{"python3"});
    complete_smoke.addFileArg(b.path("tests/pty_complete.py"));
    complete_smoke.addArtifactArg(exe);
    smoke_step.dependOn(&complete_smoke.step);
}

fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = true,
        .unwind_tables = .none,
    });
    mod.addOptions("build_options", build_options);
    return mod;
}
