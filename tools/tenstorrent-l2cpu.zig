//! Starts a tile of the big cores with the resident loader and runs programs on
//! it. A tile starts one time only until a reset of the card.

const std = @import("std");
const tt = @import("tenstorrent");
const l2cpu = tt.l2cpu;
const protocol = l2cpu.protocol;

const program = @embedFile("x280_program");
/// The layout of `Job` in `tests/x280_program.zig`.
const Job = extern struct { op: Op, harts: u32, a: u64 = 0, b: u64 = 0, c: u64 = 0, bytes: u64 = 0, repeats: u64 = 1 };
const Op = enum(u32) { hello, spin, fill, read, write, copy, scalar_copy, triad, flush, leave };

const job_address = protocol.job;
/// The arrays are below 256 MiB of the card memory of the tile.
const array_bytes = 32 << 20;
const arrays = [3]u64{ l2cpu.dram_cached + (64 << 20), l2cpu.dram_cached + (128 << 20), l2cpu.dram_cached + (192 << 20) };

const Command = enum { status, boot, hello, stream };

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const command = std.meta.stringToEnum(Command, args.next() orelse return usage()) orelse return usage();
    const card = std.fmt.parseInt(u8, args.next() orelse return usage(), 10) catch return usage();

    var device = try tt.Device.open(card);
    defer device.close();
    try device.claim();

    const state = try l2cpu.status(&device);
    std.debug.print("reset register 0x{x}, clock 0x{x:0>8} 0x{x:0>8}\n", .{ state.reset, state.clock.dividers, state.clock.post_dividers });
    if (command == .status) {
        for (0..4) |i| std.debug.print("tile {d}: {s}\n", .{ i, if (state.released(@intCast(i))) "started" else "in reset" });
        return;
    }

    const index = std.fmt.parseInt(u2, args.next() orelse return usage(), 10) catch return usage();
    try device.powerOn();
    if (command == .boot) {
        l2cpu.boot(&device, init.io, index) catch |err| {
            if (err == error.NotReady) try showResults(&device, index);
            return err;
        };
        std.debug.print("tile {d}: the loader runs on 4 harts\n", .{index});
        return;
    }
    try l2cpu.write(&device, index, protocol.program, program);
    if (command == .hello) try hello(&device, init.io, index) else try stream(&device, init.io, index);
}

/// Runs one job on `harts` harts and returns the time of all of them in ns.
fn runJob(device: *tt.Device, io: std.Io, index: u2, job: Job) !u64 {
    try l2cpu.write(device, index, job_address, std.mem.asBytes(&job));
    var sequences: [4]u32 = undefined;
    const start = std.Io.Clock.awake.now(io);
    for (0..job.harts) |hart| sequences[hart] = try l2cpu.run(device, index, @intCast(hart), protocol.program, job_address);
    for (0..job.harts) |hart| {
        const result = try l2cpu.wait(device, io, index, @intCast(hart), sequences[hart], .fromSeconds(30));
        if (result.outcome != .returned) {
            std.debug.print("hart {d}: {t}, cause 0x{x} at 0x{x}\n", .{ hart, result.outcome, result.mcause, result.mepc });
            return error.ProgramFailed;
        }
    }
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
}

/// Each hart returns a value. Then a loop that never ends gets an interrupt, and
/// the same hart runs again.
fn hello(device: *tt.Device, io: std.Io, index: u2) !void {
    const job: Job = .{ .op = .hello, .harts = 4 };
    _ = try runJob(device, io, index, job);
    for (0..4) |hart| {
        const sequence = try l2cpu.run(device, index, @intCast(hart), protocol.program, job_address);
        const result = try l2cpu.wait(device, io, index, @intCast(hart), sequence, .fromSeconds(1));
        std.debug.print("hart {d}: vector registers of {d} bytes\n", .{ hart, result.value });
    }
    var spin = job;
    spin.op = .spin;
    spin.harts = 1;
    try l2cpu.write(device, index, job_address, std.mem.asBytes(&spin));
    const sequence = try l2cpu.run(device, index, 0, protocol.program, job_address);
    if (l2cpu.wait(device, io, index, 0, sequence, .fromMilliseconds(100))) |_| return error.DidNotSpin else |err| if (err != error.Timeout) return err;
    try l2cpu.interrupt(device, index, 0);
    const result = try l2cpu.wait(device, io, index, 0, sequence, .fromSeconds(1));
    std.debug.print("endless loop on hart 0: {t} at 0x{x}\n", .{ result.outcome, result.mepc });
    _ = try runJob(device, io, index, job);
    std.debug.print("all harts run again\n", .{});
    // Firmware hands a hart back with a jump to the start of the loader.
    var leave = job;
    leave.op = .leave;
    leave.a = protocol.code;
    _ = try runJob(device, io, index, leave);
    _ = try runJob(device, io, index, job);
    std.debug.print("all harts came back to the loader and run again\n", .{});
}

fn stream(device: *tt.Device, io: std.Io, index: u2) !void {
    // The vector loops of the program need registers of 64 bytes.
    try l2cpu.write(device, index, job_address, std.mem.asBytes(&Job{ .op = .hello, .harts = 1 }));
    const width = try l2cpu.run(device, index, 0, protocol.program, job_address);
    if ((try l2cpu.wait(device, io, index, 0, width, .fromSeconds(1))).value != 64) return error.UnexpectedVectorSize;
    var job: Job = .{ .op = .fill, .harts = 4, .a = arrays[0], .b = arrays[1], .c = arrays[2], .bytes = array_bytes };
    for (arrays) |array| {
        job.a = array;
        _ = try runJob(device, io, index, job);
    }
    job.a = arrays[0];
    // The bytes that move for each byte of one array.
    const kernels = [_]struct { Op, u64 }{ .{ .read, 1 }, .{ .write, 1 }, .{ .scalar_copy, 2 }, .{ .copy, 2 }, .{ .triad, 3 } };
    for ([_]u32{ 1, 4 }) |harts| for (kernels) |kernel| {
        job.op, const factor = kernel;
        job.harts = harts;
        job.repeats = 16;
        const ns = try runJob(device, io, index, job);
        std.debug.print("{d} hart {t}: {d} MB/s\n", .{ harts, job.op, array_bytes * factor * job.repeats * 1000 / ns });
    };
    // No modified line may stay, to be written to card memory later.
    job.op = .flush;
    job.harts = 4;
    _ = try runJob(device, io, index, job);
}

fn usage() error{Usage} {
    std.debug.print("usage: tenstorrent-l2cpu status CARD | boot CARD TILE | hello CARD TILE | stream CARD TILE\n", .{});
    return error.Usage;
}

/// What the harts left behind. Call it only while the power vote is held.
fn showResults(device: *tt.Device, index: u2) !void {
    for (0..4) |hart| {
        var result: protocol.Result = undefined;
        try device.read(l2cpu.tiles[index], protocol.results + hart * @sizeOf(protocol.Result), std.mem.asBytes(&result));
        std.debug.print("hart {d}: ready 0x{x}, sequence {d}, cause 0x{x} at 0x{x}\n", .{ hart, result.ready, result.sequence, result.mcause, result.mepc });
    }
}
