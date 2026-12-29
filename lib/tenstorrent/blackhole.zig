const std = @import("std");

/// Translated NoC coordinates.
pub const Coord = struct { x: u8, y: u8 };

pub const l1_size = 1536 * 1024;
/// The top 16 MiB of each bank is not reachable over the NoC.
pub const dram_bank_size: u64 = 4 * 1024 * 1024 * 1024 - 16 * 1024 * 1024;
pub const dram_bank_count = 8;

/// The 120 compute tiles of a p150a.
pub const tensix_tiles: [120]Coord = blk: {
    var tiles: [120]Coord = undefined;
    var i = 0;
    for ([_]u8{ 1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 13, 14 }) |x| {
        for (2..12) |y| {
            tiles[i] = .{ .x = x, .y = y };
            i += 1;
        }
    }
    std.debug.assert(i == tiles.len);
    break :blk tiles;
};

/// The 12 Ethernet tiles of a p150a.
pub const eth_tiles: [12]Coord = blk: {
    var tiles: [12]Coord = undefined;
    for (&tiles, 0..) |*tile, i| tile.* = .{ .x = 20 + i, .y = 25 };
    break :blk tiles;
};

/// The soft reset bits of the two cores of an Ethernet tile.
pub const eth_core0_reset: u32 = 1 << 11;
pub const eth_core1_reset: u32 = 1 << 12;

pub fn isEthernet(tile: Coord) bool {
    return tile.y == 25 and tile.x >= 20 and tile.x < 32;
}

/// The tiles of the big cores.
pub const l2cpu_tiles = [4]Coord{ .{ .x = 8, .y = 3 }, .{ .x = 8, .y = 9 }, .{ .x = 8, .y = 5 }, .{ .x = 8, .y = 7 } };

/// An access to these tiles without a vote for power can take down the PCIe link.
pub fn needsPower(tile: Coord) bool {
    for (l2cpu_tiles) |t| {
        if (t.x == tile.x and t.y == tile.y) return true;
    }
    return isTensix(tile);
}

pub fn isTensix(tile: Coord) bool {
    for (tensix_tiles) |t| {
        if (t.x == tile.x and t.y == tile.y) return true;
    }
    return false;
}

pub const Rectangle = struct { start: Coord, end: Coord };

/// `tensix_tiles` as two rectangles, for a multicast.
pub const tensix_rectangles = [_]Rectangle{
    .{ .start = .{ .x = 1, .y = 2 }, .end = .{ .x = 7, .y = 11 } },
    .{ .start = .{ .x = 10, .y = 2 }, .end = .{ .x = 14, .y = 11 } },
};

test "the rectangles hold all compute tiles and nothing else" {
    var count: usize = 0;
    for (tensix_rectangles) |r| {
        count += @as(usize, r.end.x - r.start.x + 1) * (r.end.y - r.start.y + 1);
    }
    try std.testing.expectEqual(tensix_tiles.len, count);
    for (tensix_tiles) |t| {
        var holders: usize = 0;
        for (tensix_rectangles) |r| {
            if (t.x >= r.start.x and t.x <= r.end.x and t.y >= r.start.y and t.y <= r.end.y) holders += 1;
        }
        try std.testing.expectEqual(1, holders);
    }
}

/// The PCIe tile that goes to the host. Its NoC addresses are host memory.
pub const pcie_tile: Coord = .{ .x = 19, .y = 24 };

pub fn dramTile(bank: u3) Coord {
    return .{ .x = 17 + @as(u8, bank / 4), .y = 12 + 3 * @as(u8, bank % 4) };
}

pub const reg = struct {
    pub const soft_reset = 0xFFB1_21B0;
    /// The NoC coordinates of the tile, y << 6 | x.
    pub const noc_id_logical = 0xFFB2_0148;
    pub const eth_core1_reset_pc = 0xFFB1_4008;
    pub const trisc0_reset_pc = 0xFFB1_2228;
    pub const trisc_reset_pc_override = 0xFFB1_2234;
    pub const ncrisc_reset_pc = 0xFFB1_2238;
    pub const ncrisc_reset_pc_override = 0xFFB1_223C;
};

pub const Core = enum {
    brisc,
    trisc0,
    trisc1,
    trisc2,
    ncrisc,

    pub fn resetBit(core: Core) u32 {
        return switch (core) {
            .brisc => 1 << 11,
            .trisc0 => 1 << 12,
            .trisc1 => 1 << 13,
            .trisc2 => 1 << 14,
            .ncrisc => 1 << 18,
        };
    }
};

pub const core_reset_mask: u32 = blk: {
    var mask: u32 = 0;
    for (std.enums.values(Core)) |core| mask |= core.resetBit();
    break :blk mask;
};

/// `lui t0` and `jalr x0` to `entry`. BRISC starts at address 0.
pub fn jumpTo(entry: u32) [2]u32 {
    const upper = (entry +% 0x800) & 0xFFFF_F000;
    const lower = (entry -% upper) & 0xFFF;
    return .{ upper | 0x2B7, (lower << 20) | 0x28067 };
}

test "tile list has each tile once and skips column 8 and 9" {
    for (tensix_tiles, 0..) |a, i| {
        try std.testing.expect(a.x != 8 and a.x != 9);
        for (tensix_tiles[i + 1 ..]) |b| try std.testing.expect(a.x != b.x or a.y != b.y);
    }
}

test "dram banks map to two columns of four" {
    try std.testing.expectEqual(Coord{ .x = 17, .y = 12 }, dramTile(0));
    try std.testing.expectEqual(Coord{ .x = 18, .y = 21 }, dramTile(7));
}

test "core reset mask holds only the five cores" {
    try std.testing.expectEqual(@as(u32, 0x47800), core_reset_mask);
}

test "jump encodes entries with a low part above and below 0x800" {
    try std.testing.expectEqual([2]u32{ 0x000012B7, 0x00028067 }, jumpTo(0x1000));
    try std.testing.expectEqual([2]u32{ 0x000122B7, 0xFFC28067 }, jumpTo(0x11FFC));
}
