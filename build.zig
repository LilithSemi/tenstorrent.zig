const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = b.addModule("tenstorrent", .{
        .root_source_file = b.path("lib/tenstorrent.zig"),
        .target = target,
        .optimize = optimize,
    });

    // A module of its own, so that firmware can use it without the driver.
    const mailbox = b.addModule("tenstorrent-mailbox", .{
        .root_source_file = b.path("lib/tenstorrent-mailbox.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_module.addImport("tenstorrent-mailbox", mailbox);

    // The program for an Ethernet tile that `relay.load` uses.
    const tile_cpu = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{.m}),
    });
    const relay = tileProgram(b, tile_cpu, "relay", "lib/tenstorrent/relay.s", "lib/tenstorrent/relay.ld");
    root_module.addAnonymousImport("relay_elf", .{ .root_source_file = relay });

    const tests = b.addTest(.{ .root_module = root_module });
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const check_step = b.step("check", "Compile the tests without a run, for cross targets");
    check_step.dependOn(&tests.step);

    const mailbox_tests = b.addTest(.{ .root_module = mailbox });
    test_step.dependOn(&b.addRunArtifact(mailbox_tests).step);
    check_step.dependOn(&mailbox_tests.step);

    const info = b.addExecutable(.{
        .name = "tenstorrent-info",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tenstorrent-info.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    b.installArtifact(info);
    check_step.dependOn(&info.step);

    const run_tool = b.addExecutable(.{
        .name = "tenstorrent-run",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tenstorrent-run.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    b.installArtifact(run_tool);
    check_step.dependOn(&run_tool.step);

    const run_tool_tests = b.addTest(.{ .root_module = run_tool.root_module });
    test_step.dependOn(&b.addRunArtifact(run_tool_tests).step);
    check_step.dependOn(&run_tool_tests.step);

    const sim_tool = b.addExecutable(.{
        .name = "tenstorrent-sim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tenstorrent-sim.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    const sim_copy = tileProgram(b, tile_cpu, "sim_copy", "tests/sim_copy.s", "tests/link.ld");
    sim_tool.root_module.addAnonymousImport("sim_copy", .{ .root_source_file = sim_copy });
    const sim_step = b.step("sim", "Build the check of the driver against the simulator ttsim");
    sim_step.dependOn(&b.addInstallArtifact(sim_tool, .{}).step);
    check_step.dependOn(&sim_tool.step);

    const bench = b.addTest(.{
        .name = "tenstorrent-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    const bench_tile = tileProgram(b, tile_cpu, "bench_tile", "tests/bench_tile.s", "tests/link.ld");
    bench.root_module.addAnonymousImport("bench_tile", .{ .root_source_file = bench_tile });
    const bench_step = b.step("bench-hw", "Build the card to card benchmark, for a run on the card host");
    bench_step.dependOn(&b.addInstallArtifact(bench, .{}).step);
    check_step.dependOn(&bench.step);

    const big_cpu = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv64 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c, .d, .v, .zicsr, .zifencei }),
    });
    const loader = bigProgram(b, big_cpu, "loader", "lib/tenstorrent/x280/loader.zig", "lib/tenstorrent/x280/loader.ld", &.{});
    root_module.addAnonymousImport("x280_loader", .{ .root_source_file = loader });

    const l2cpu_tool = b.addExecutable(.{
        .name = "tenstorrent-l2cpu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tenstorrent-l2cpu.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    const x280_program = bigProgram(b, big_cpu, "x280_program", "tests/x280_program.zig", "tests/x280.ld", &.{});
    l2cpu_tool.root_module.addAnonymousImport("x280_program", .{ .root_source_file = x280_program });
    b.installArtifact(l2cpu_tool);
    check_step.dependOn(&l2cpu_tool.step);

    // Firmware that a monitor can test itself with, at `l2cpu.protocol.program`.
    const firmware = bigProgram(b, big_cpu, "mailbox_firmware", "tests/mailbox_firmware.zig", "tests/x280.ld", &.{.{
        .name = "tenstorrent-mailbox",
        .module = b.createModule(.{ .root_source_file = b.path("lib/tenstorrent-mailbox.zig") }),
    }});
    l2cpu_tool.root_module.addAnonymousImport("mailbox_firmware", .{ .root_source_file = firmware });
    b.addNamedLazyPath("mailbox-test-firmware", firmware);
    b.addNamedLazyPath("x280-device-tree", b.path("dts/blackhole-x280.dts"));

    const test_filters = b.option([]const []const u8, "test-filter", "Build only the hardware tests with this text in the name") orelse &.{};
    const hw_tests = b.addTest(.{
        .filters = test_filters,
        .name = "tenstorrent-hw-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/hw.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tenstorrent", .module = root_module }},
        }),
    });
    for ([_][]const u8{ "host_copy", "eth_send", "relay_tile" }) |name| {
        const program = tileProgram(b, tile_cpu, name, b.fmt("tests/{s}.s", .{name}), "tests/link.ld");
        hw_tests.root_module.addAnonymousImport(name, .{ .root_source_file = program });
    }
    const hw_step = b.step("test-hw", "Build the tests that open a card, for a run on the card host");
    hw_step.dependOn(&b.addInstallArtifact(hw_tests, .{}).step);
    check_step.dependOn(&hw_tests.step);
}

/// A flat binary for the big cores.
fn bigProgram(b: *std.Build, cpu: std.Build.ResolvedTarget, name: []const u8, source: []const u8, script: []const u8, imports: []const std.Build.Module.Import) std.Build.LazyPath {
    const program = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .imports = imports,
            .root_source_file = b.path(source),
            .target = cpu,
            .optimize = .ReleaseSmall,
            .code_model = .medium,
        }),
    });
    program.setLinkerScript(b.path(script));
    return b.addObjCopy(program.getEmittedBin(), .{ .format = .binary }).getOutput();
}

fn tileProgram(b: *std.Build, cpu: std.Build.ResolvedTarget, name: []const u8, source: []const u8, script: []const u8) std.Build.LazyPath {
    const program = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .target = cpu, .optimize = .ReleaseSmall }),
    });
    program.root_module.addAssemblyFile(b.path(source));
    program.root_module.addIncludePath(b.path("tests"));
    program.setLinkerScript(b.path(script));
    return program.getEmittedBin();
}
