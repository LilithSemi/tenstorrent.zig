//! The links between cards. Each Ethernet tile has two cores. The first runs the
//! firmware that keeps the link up and this driver never touches it. The second
//! is free for a program that sends on the link.

const std = @import("std");
const blackhole = @import("blackhole.zig");
const Program = @import("Program.zig");
const Coord = blackhole.Coord;

/// The firmware of the first core is at this address and up.
pub const l1_end = 0x70000;

const noc_id_logical = 0xFFB2_0148;
const port_status = 0x7CC04;
const local_info = 0x7CFC0;
const remote_info = 0x7CFE0;
const port_up = 1;
/// A read from a card with no link returns this value.
const lost = 0xFFFF_FFFF;

pub const Link = struct {
    tile: Coord,
    board: u64,
    remote_board: u64,
    remote_tile: Coord,
};

/// Null if the port of `tile` is not up.
pub fn link(card: anytype, tile: Coord) !?Link {
    if (!blackhole.isEthernet(tile)) return error.NotEthernet;
    // A read of a wrong tile must not look like a link.
    const id = try read32(card, tile, noc_id_logical);
    if (id & 0xFFF != @as(u32, tile.y) << 6 | tile.x) return error.WrongTile;
    if (try read32(card, tile, port_status) != port_up) return null;
    const remote_port: u8 = @truncate(try read32(card, tile, remote_info) >> 24);
    if (remote_port >= blackhole.eth_tiles.len) return error.WrongTile;
    return .{
        .tile = tile,
        .board = try read64(card, tile, local_info + 4),
        .remote_board = try read64(card, tile, remote_info + 4),
        .remote_tile = blackhole.eth_tiles[remote_port],
    };
}

/// Puts a program for the second core in an Ethernet tile. The core stays in
/// reset. Call `stop` before the card closes, or `Device.holdEthernetOnClose`.
pub fn load(card: anytype, tile: Coord, image: Program.Image) !void {
    for (image.segments) |segment| {
        if (segment.address > l1_end or segment.bytes.len > l1_end - segment.address) return error.OutOfBounds;
    }
    // A core that starts outside the program runs old memory.
    for (image.segments) |segment| {
        if (image.entry >= segment.address and image.entry - segment.address + 4 <= segment.bytes.len) break;
    } else return error.BadEntry;
    if (image.entry % 4 != 0) return error.BadEntry;
    // A core that runs belongs to another program.
    if (try softReset(card, tile) & blackhole.eth_core1_reset == 0) return error.CoreRunning;
    for (image.segments) |segment| try card.write(tile, segment.address, segment.bytes);
    try write32(card, tile, blackhole.reg.eth_core1_reset_pc, image.entry);
    if (try read32(card, tile, blackhole.reg.eth_core1_reset_pc) != image.entry) return error.EntryNotSet;
}

pub fn start(card: anytype, tile: Coord) !void {
    const value = try softReset(card, tile);
    try write32(card, tile, blackhole.reg.soft_reset, value & ~blackhole.eth_core1_reset);
}

pub fn stop(card: anytype, tile: Coord) !void {
    const value = try softReset(card, tile);
    try write32(card, tile, blackhole.reg.soft_reset, value | blackhole.eth_core1_reset);
    if (try softReset(card, tile) & blackhole.eth_core1_reset == 0) return error.NotStopped;
}

fn softReset(card: anytype, tile: Coord) !u32 {
    if (!blackhole.isEthernet(tile)) return error.NotEthernet;
    const value = try read32(card, tile, blackhole.reg.soft_reset);
    // With the link core in reset, something else is wrong. Do not write.
    if (value & blackhole.eth_core0_reset != 0) return error.LinkCoreHeld;
    return value;
}

fn read32(card: anytype, tile: Coord, address: u64) !u32 {
    var bytes: [4]u8 = undefined;
    try card.read(tile, address, &bytes);
    const value = std.mem.readInt(u32, &bytes, .little);
    if (value == lost) return error.CardLost;
    return value;
}

/// The high word is first.
fn read64(card: anytype, tile: Coord, address: u64) !u64 {
    const high = try read32(card, tile, address);
    return @as(u64, high) << 32 | try read32(card, tile, address + 4);
}

fn write32(card: anytype, tile: Coord, address: u64, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try card.write(tile, address, &bytes);
}

const FakeTile = struct {
    soft_reset: u32 = 0x47000,
    reset_pc: u32 = 0,
    status: u32 = port_up,
    id: u32 = 25 << 6 | 24,
    writes: usize = 0,
    code: [8]u8 = @splat(0),

    fn read(card: *FakeTile, _: Coord, address: u64, buf: []u8) !void {
        const value: u32 = switch (address) {
            blackhole.reg.soft_reset => card.soft_reset,
            blackhole.reg.eth_core1_reset_pc => card.reset_pc,
            noc_id_logical => card.id,
            port_status => card.status,
            local_info + 4 => 0x0000_0403,
            local_info + 8 => 0x3191_413A,
            remote_info => 0x0506_0002,
            remote_info + 4 => 0x0000_0403,
            remote_info + 8 => 0x3191_40F8,
            else => unreachable,
        };
        std.mem.writeInt(u32, buf[0..4], value, .little);
    }

    fn write(card: *FakeTile, _: Coord, address: u64, bytes: []const u8) !void {
        card.writes += 1;
        switch (address) {
            blackhole.reg.soft_reset => card.soft_reset = std.mem.readInt(u32, bytes[0..4], .little),
            blackhole.reg.eth_core1_reset_pc => card.reset_pc = std.mem.readInt(u32, bytes[0..4], .little),
            else => @memcpy(card.code[@intCast(address - 0x1000)..][0..bytes.len], bytes),
        }
    }
};

const test_tile: Coord = .{ .x = 24, .y = 25 };
const test_image: Program.Image = .{ .entry = 0x1000, .segments = &.{.{ .address = 0x1000, .bytes = "code" }} };

test "start and stop change only the reset bit of the second core" {
    var card: FakeTile = .{};
    try load(&card, test_tile, test_image);
    try std.testing.expectEqualStrings("code", card.code[0..4]);
    try std.testing.expectEqual(0x1000, card.reset_pc);
    try std.testing.expectEqual(0x47000, card.soft_reset);
    try start(&card, test_tile);
    try std.testing.expectEqual(0x46000, card.soft_reset);
    try stop(&card, test_tile);
    try std.testing.expectEqual(0x47000, card.soft_reset);
}

test "a program in the firmware area gets no write" {
    var card: FakeTile = .{};
    const image: Program.Image = .{ .entry = 0x1000, .segments = &.{.{ .address = l1_end - 2, .bytes = "code" }} };
    try std.testing.expectError(error.OutOfBounds, load(&card, test_tile, image));
    try std.testing.expectEqual(0, card.writes);
}

test "a held link core or a compute tile gets no write" {
    var card: FakeTile = .{ .soft_reset = 0x47800 };
    try std.testing.expectError(error.LinkCoreHeld, stop(&card, test_tile));
    try std.testing.expectError(error.NotEthernet, start(&card, .{ .x = 1, .y = 2 }));
    try std.testing.expectEqual(0, card.writes);
}

test "load does not take a second core that runs" {
    var card: FakeTile = .{ .soft_reset = 0x46000 };
    try std.testing.expectError(error.CoreRunning, load(&card, test_tile, test_image));
    try std.testing.expectEqual(0, card.writes);
}

test "a link gives the other board and tile" {
    var card: FakeTile = .{};
    const found = (try link(&card, test_tile)).?;
    try std.testing.expectEqual(0x0000_0403_3191_413A, found.board);
    try std.testing.expectEqual(0x0000_0403_3191_40F8, found.remote_board);
    // Byte 3 of the word is the port. Byte 2 is a different number that is equal
    // to it for some ports only.
    try std.testing.expectEqual(Coord{ .x = 25, .y = 25 }, found.remote_tile);
}

test "a port that is down has no link, and a wrong tile is an error" {
    var card: FakeTile = .{ .status = 3 };
    try std.testing.expectEqual(null, try link(&card, test_tile));
    card.id = 0;
    try std.testing.expectError(error.WrongTile, link(&card, test_tile));
}

test "an entry outside all segments gets no write" {
    var card: FakeTile = .{};
    const image: Program.Image = .{ .entry = 0x2000, .segments = test_image.segments };
    try std.testing.expectError(error.BadEntry, load(&card, test_tile, image));
    try std.testing.expectEqual(0, card.writes);
}
