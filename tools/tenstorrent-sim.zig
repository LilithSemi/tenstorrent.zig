//! Checks the driver against ttsim, without a card:
//!   tenstorrent-sim PATH/libttsim.so

const std = @import("std");
const tt = @import("tenstorrent");

const Device = tt.sim.Device;
const Launcher = tt.launcher.Launcher(Device);

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: tenstorrent-sim PATH/libttsim.so\n", .{});
        return error.Usage;
    }
    var simulator: tt.sim.Simulator = undefined;
    try simulator.init(args[1], .{});
    defer simulator.deinit();
    var device = try simulator.open(0);
    defer device.close();
    try device.claim();
    try device.powerOn();
    for (tt.blackhole.tensix_tiles) |tile| {
        const id = try word(&device, tile, tt.blackhole.reg.noc_id_logical);
        if (id & 0xFFF != @as(u32, tile.y) << 6 | tile.x) return error.WrongTile;
    }
    try memory(&device);
    try twoDevices(&device);
    try timed(init.io, "add one on all tiles", addOne, &device);
    try timed(init.io, "copy through host memory", hostCopy, &device);
}

fn timed(io: std.Io, name: []const u8, run: fn (std.Io, *Device) anyerror!void, device: *Device) !void {
    const from = std.Io.Clock.awake.now(io);
    const clocks = device.t.simulator.now();
    try run(io, device);
    const ns = from.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    std.debug.print("{s}: ok, {d} clocks in {d} us\n", .{ name, device.t.simulator.now() - clocks, @divTrunc(ns, std.time.ns_per_us) });
}

fn word(device: *Device, tile: tt.blackhole.Coord, address: u64) !u32 {
    var bytes: [4]u8 = undefined;
    try device.read(tile, address, &bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

fn memory(device: *Device) !void {
    var data: [4099]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 31);
    var out: [data.len]u8 = undefined;
    // The offset crosses the end of a window.
    const offset = 2 * 1024 * 1024 - 101;
    for (0..tt.blackhole.dram_bank_count) |bank| {
        const tile = tt.blackhole.dramTile(@intCast(bank));
        try device.writeBulk(tile, offset, &data);
        try device.read(tile, offset, &out);
        if (!std.mem.eql(u8, &data, &out)) return error.WrongCardMemory;
    }
    try device.writeAll(tt.layout.data, data[0..1024], .ordered);
    for (tt.blackhole.tensix_tiles) |tile| {
        try device.read(tile, tt.layout.data, out[0..1024]);
        if (!std.mem.eql(u8, data[0..1024], out[0..1024])) return error.WrongTileMemory;
    }
    std.debug.print("tile numbers, card memory and multicast: ok\n", .{});
}

/// A second open device of the same card must not move the windows of the first.
fn twoDevices(first: *Device) !void {
    var second = try first.t.simulator.open(0);
    try second.powerOn();
    const tiles = tt.blackhole.tensix_tiles;
    try first.write(tiles[0], tt.layout.data, "aaaa");
    try second.write(tiles[1], tt.layout.data, "bbbb");
    try first.write(tiles[0], tt.layout.data + 4, "cccc");
    var out: [8]u8 = undefined;
    try second.read(tiles[0], tt.layout.data, &out);
    if (!std.mem.eql(u8, &out, "aaaacccc")) return error.WrongTileMemory;
    second.close();
    var third = try first.t.simulator.open(0);
    defer third.close();
    if (third.claim()) return error.ClaimLost else |err| if (err != error.CardInUse) return err;
    std.debug.print("two devices on one card: ok\n", .{});
}

/// Adds 1 to the word at 0x29000.
const add_one = [_]u32{
    0x0002_92B7, // lui  t0, 0x29
    0x0002_A303, // lw   t1, 0(t0)
    0x0013_0313, // addi t1, t1, 1
    0x0062_A223, // sw   t1, 4(t0)
    0x0FF0_000F, // fence
    0x0002_A2B7, // lui  t0, 0x2a
    0x0010_0313, // li   t1, 1
    0x0062_A023, // sw   t1, 0(t0)
    0x0000_006F, // j    .
};

fn addOne(io: std.Io, device: *Device) !void {
    const program: tt.Program = .{
        .brisc = .{
            .entry = tt.layout.brisc_code,
            .segments = &.{.{ .address = tt.layout.brisc_code, .bytes = std.mem.sliceAsBytes(&add_one) }},
        },
        .args_address = tt.layout.args,
        .args_size_max = 8,
        .done_address = tt.layout.done,
    };
    const tiles = &tt.blackhole.tensix_tiles;
    var launcher = try Launcher.load(device, tiles, &program);
    defer launcher.stop() catch {};
    var inputs: [tiles.len]u32 = undefined;
    var views: [tiles.len][]const u8 = undefined;
    for (&inputs, &views, 0..) |*input, *view, i| {
        input.* = @intCast(1000 * i);
        view.* = std.mem.asBytes(input);
    }
    try launcher.start(&views);
    try launcher.wait(io, .fromSeconds(60));
    for (tiles, inputs) |tile, input| {
        if (try word(device, tile, tt.layout.args + 4) != input + 1) return error.WrongSum;
    }
}

fn hostCopy(io: std.Io, device: *Device) !void {
    const tile = tt.blackhole.tensix_tiles[0];
    const host = try device.allocHost(256 * 1024);
    defer device.freeHost(host) catch {};
    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(@embedFile("sim_copy"), &segments),
        .args_address = tt.layout.args,
        .args_size_max = 36,
        .done_address = tt.layout.done,
    };
    var launcher = try Launcher.load(device, &.{tile}, &program);
    defer launcher.stop() catch {};
    const len = 1536;
    // The input crosses a multiple of 4 GiB.
    const input = host.bytes[host.bytes.len / 2 - 512 ..][0..len];
    const output = host.bytes[0..len];
    for (1..21) |round| {
        for (input, 0..) |*b, i| b.* = @truncate(round *% 131 +% i *% 7);
        const from = host.noc_address + host.bytes.len / 2 - 512;
        const to = host.noc_address;
        const flag = to + 8192;
        const pcie = tt.blackhole.pcie_tile;
        const args = [_]u32{
            @truncate(from),                @truncate(from >> 32), len,             @intCast(round),
            @truncate(to),                  @truncate(to >> 32),   @truncate(flag), @truncate(flag >> 32),
            @as(u32, pcie.y) << 6 | pcie.x,
        };
        try launcher.start(&.{std.mem.sliceAsBytes(&args)});
        try launcher.wait(io, .fromSeconds(60));
        if (std.mem.readInt(u32, host.bytes[8192..][0..4], .little) != round) return error.NoFlag;
        if (!std.mem.eql(u8, input, output)) return error.WrongCopy;
    }
}
