//! Compares PCIe with the Ethernet relay between cards 0 and 2.

const std = @import("std");
const tt = @import("tenstorrent");

const Coord = tt.blackhole.Coord;
const Launcher = tt.launcher.Launcher(tt.Device);

const block = 0x40000;
/// The word of a round trip over PCIe.
const signal = 0x4A000;
const links = 4;

const Args = extern struct {
    mode: u32,
    eth: u32,
    count: u32,
    len: u32 = 16,
    destination_low: u32 = 0,
    destination_high: u32 = 0,
    flag: u32 = 0,
    relayed: u32 = 0,
    own: u32 = 0,
};

fn program(segments: *[tt.Program.max_segments]tt.Program.Segment) !tt.Program {
    return .{
        .brisc = try tt.elf.image(@embedFile("bench_tile"), segments),
        .args_address = tt.layout.args,
        .args_size_max = @sizeOf(Args),
        .done_address = tt.layout.done,
    };
}

fn noc(tile: Coord) u32 {
    return @as(u32, tile.y) << 6 | tile.x;
}

/// Eth tiles 24 to 27 of card 0 go to card 2.
fn nearEth(i: usize) Coord {
    return .{ .x = @intCast(24 + i), .y = 25 };
}

const Cards = struct {
    far: tt.Device,
    near: tt.Device,
    far_eth: [links]Coord,
    tiles: []const Coord,

    fn open(cards: *Cards) !void {
        cards.far = try tt.Device.open(2);
        cards.near = try tt.Device.open(0);
        cards.tiles = tt.blackhole.tensix_tiles[0..links];
        for ([_]*tt.Device{ &cards.near, &cards.far }) |device| {
            try device.claim();
            try device.powerOn();
            for (cards.tiles) |tile| try device.holdCoresOnClose(tile);
        }
        for (&cards.far_eth, 0..) |*far_eth, i| {
            const found = (try tt.ethernet.link(&cards.near, nearEth(i))) orelse return error.NoLink;
            const other = (try tt.ethernet.link(&cards.far, found.remote_tile)) orelse return error.NoLink;
            if (other.board != found.remote_board or !std.meta.eql(other.remote_tile, nearEth(i))) return error.WrongCard;
            far_eth.* = found.remote_tile;
            try cards.near.holdEthernetOnClose(nearEth(i));
            try cards.far.holdEthernetOnClose(far_eth.*);
        }
    }

    fn close(cards: *Cards) void {
        for (0..links) |i| {
            tt.ethernet.stop(&cards.near, nearEth(i)) catch {};
            tt.ethernet.stop(&cards.far, cards.far_eth[i]) catch {};
        }
        cards.near.close();
        cards.far.close();
    }

    fn startRelays(cards: *Cards, count: usize) !void {
        const zero: [links * 16]u8 = @splat(0);
        for (0..count) |i| {
            for ([_]struct { *tt.Device, Coord }{ .{ &cards.near, nearEth(i) }, .{ &cards.far, cards.far_eth[i] } }) |end| {
                const device, const eth = end;
                try tt.ethernet.stop(device, eth);
                try tt.relay.load(device, eth);
                try device.write(eth, tt.relay.first_address, &zero);
                var cleared: [4]u8 = undefined;
                try device.read(eth, tt.relay.first_address, &cleared);
                try tt.ethernet.start(device, eth);
            }
        }
    }
};

/// Sends `count` blocks of `len` bytes from each of `senders` tiles and returns
/// MB/s for all of them together.
fn stream(cards: *Cards, relayed: bool, senders: usize, len: u32, count: u32) !u64 {
    const tiles = cards.tiles[0..senders];
    if (relayed) try cards.startRelays(senders);

    var data: [tt.relay.buffer_size]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 7 +% i / 256 +% 1);
    var args: [links]Args = undefined;
    var bytes: [links][]const u8 = undefined;
    for (tiles, 0..) |tile, i| {
        try cards.near.write(tile, block, data[0..len]);
        const destination: u64 = if (relayed)
            tt.relay.receive_area
        else
            try cards.near.mapPeer(&cards.far, tile, block);
        args[i] = .{
            .mode = @intFromBool(relayed),
            .eth = noc(nearEth(i)),
            .count = count,
            .len = len,
            .destination_low = @truncate(destination),
            .destination_high = @truncate(destination >> 32),
            .flag = tt.relay.first_address,
        };
        bytes[i] = std.mem.asBytes(&args[i]);
    }

    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    var launcher = try Launcher.load(&cards.near, tiles, &try program(&segments));
    defer launcher.stop() catch {};
    const io = std.testing.io;
    const start = std.Io.Clock.awake.now(io);
    try launcher.start(bytes[0..senders]);
    try launcher.wait(io, .fromSeconds(5));
    const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();

    // The data must be at the other end.
    var out: [tt.relay.buffer_size]u8 = undefined;
    for (tiles, 0..) |tile, i| {
        if (relayed) {
            try cards.far.read(cards.far_eth[i], tt.relay.receive_area, out[0..len]);
        } else {
            try cards.far.read(tile, block, out[0..len]);
        }
        try std.testing.expectEqualSlices(u8, data[0..len], out[0..len]);
    }
    const total = @as(u64, len) * count * senders;
    return @intCast(@divTrunc(total * 1000, @as(u64, @intCast(ns))));
}

/// The mean time of one round trip of a flag, in ns.
fn roundTrip(cards: *Cards, relayed: bool, count: u32) !u64 {
    const tiles = cards.tiles[0..1];
    const tile = tiles[0];
    const flag = tt.relay.first_address;
    if (relayed) try cards.startRelays(1);
    try cards.near.write(tile, signal, &@as([4]u8, @splat(0)));
    try cards.far.write(tile, signal, &@as([4]u8, @splat(0)));

    var first: Args = .{ .mode = 2, .eth = noc(nearEth(0)), .count = count, .flag = flag, .relayed = @intFromBool(relayed), .own = if (relayed) flag else signal };
    var second = first;
    second.mode = 3;
    second.eth = noc(cards.far_eth[0]);
    if (!relayed) {
        const to_far = try cards.near.mapPeer(&cards.far, tile, signal);
        const to_near = try cards.far.mapPeer(&cards.near, tile, signal);
        first.destination_low = @truncate(to_far);
        first.destination_high = @truncate(to_far >> 32);
        second.destination_low = @truncate(to_near);
        second.destination_high = @truncate(to_near >> 32);
    }

    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    var sender = try Launcher.load(&cards.near, tiles, &try program(&segments));
    defer sender.stop() catch {};
    var echo = try Launcher.load(&cards.far, tiles, &try program(&segments));
    defer echo.stop() catch {};
    const io = std.testing.io;
    try echo.start(&.{std.mem.asBytes(&second)});
    const start = std.Io.Clock.awake.now(io);
    try sender.start(&.{std.mem.asBytes(&first)});
    try sender.wait(io, .fromSeconds(5));
    const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    try echo.wait(io, .fromSeconds(1));
    return @intCast(@divTrunc(ns, count));
}

test "PCIe and the ethernet relay between two cards" {
    var cards: Cards = undefined;
    try cards.open();
    defer cards.close();

    for ([_]bool{ true, false }) |relayed| {
        const name = if (relayed) "relay" else "pcie";
        std.debug.print("\n{s}: round trip {d} ns", .{ name, try roundTrip(&cards, relayed, 20_000) });
        for ([_]usize{ 1, links }) |senders| {
            for ([_]u32{ 1024, 4096, 16 * 1024 }) |len| {
                // A short run first, then 256 MB for each sender.
                _ = try stream(&cards, relayed, senders, len, 1024);
                const rate = try stream(&cards, relayed, senders, len, (256 * 1024 * 1024) / len);
                std.debug.print("\n{s}: {d} sender, {d} byte blocks, {d} MB/s", .{ name, senders, len, rate });
            }
        }
    }
}
