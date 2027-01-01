//! Starts the big RISC-V cores of a p150a. Each of the 4 tiles has 4 SiFive X280
//! harts. A tile leaves reset one time only. Only a reset of the full card puts
//! it back.
//!
//! Register facts are from github.com/tenstorrent/tt-isa-documentation and
//! github.com/tenstorrent-riscv-software/tt-bh-linux.

const std = @import("std");
const blackhole = @import("blackhole.zig");
const Coord = blackhole.Coord;
const Device = @import("Device.zig").Device;

pub const tiles = blackhole.l2cpu_tiles;

pub const protocol = @import("x280/protocol.zig");
pub const mailbox = @import("tenstorrent-mailbox");
/// The card memory from `protocol.code` that `load` does not write.
const reserved = protocol.size + mailbox.size;

comptime {
    if (mailbox.loader != protocol.code or mailbox.address != protocol.data + protocol.size)
        @compileError("the mailbox follows the loader");
}

/// The start of the card memory of a tile, through the caches and past them.
pub const dram_cached: u64 = 0x4000_3000_0000;
pub const dram: u64 = 0x0000_3000_0000;

/// The part of card memory that `mapMemory` gives, from `dram_cached`. It is
/// what one large window reaches.
pub const mapped_size = large_base + (4 << 30) - dram_cached;
const large_base: u64 = 0x4000_0000_0000;

const loader = @embedFile("x280_loader");
const prefetcher = 0x0203_0000;
/// The last of the 16 ways of the L3 that is cache. The rest is on chip memory.
const way_enable = 0x0201_0008;
const dram_size = 4 << 30;

const arc: Coord = .{ .x = 8, .y = 0 };
const reset_register = 0x8003_0014;
const pll_dividers = 0x8002_0504;
const pll_post_dividers = 0x8002_0514;
/// One address of 8 bytes for each hart.
const reset_vectors = 0xFFFF_F7FE_FFF1_0000;

fn resetBit(index: u2) u32 {
    return @as(u32, 1) << (@as(u5, index) + 4);
}

/// The clock of the L2CPU tiles.
pub const Clock = struct {
    dividers: u32,
    post_dividers: u32,

    /// 200 MHz, the rate for the release from reset.
    fn slow(current: Clock) Clock {
        return .{ .dividers = current.dividers & 0xFFFF | 128 << 16, .post_dividers = 0x0F0F_0F0F };
    }

    pub fn feedback(clock: Clock) u16 {
        return @intCast(clock.dividers >> 16);
    }
};

pub const Status = struct {
    reset: u32,
    clock: Clock,

    pub fn released(state: Status, index: u2) bool {
        return state.reset & resetBit(index) != 0;
    }
};

/// Reads the state. It changes nothing.
pub fn status(card: anytype) !Status {
    const reset = try read32(card, arc, reset_register);
    // Bits 4 to 7 are the tiles. Bits 0 to 3 are reserved and can read as 1.
    if (reset > 0xFF) return error.UnexpectedRegister;
    return .{ .reset = reset, .clock = try readClock(card) };
}

fn readClock(card: anytype) !Clock {
    const clock: Clock = .{
        .dividers = try read32(card, arc, pll_dividers),
        .post_dividers = try read32(card, arc, pll_post_dividers),
    };
    // A value that is not a clock means a wrong address. Write nothing then.
    if (clock.feedback() < 50 or clock.feedback() > 200) return error.UnexpectedRegister;
    return clock;
}

/// Changes one divider by one step for each write, so that the clock never jumps.
fn setClock(card: anytype, target: Clock) !void {
    var now = try readClock(card);
    try stepPostDividers(card, &now, target, .up);
    while (now.feedback() != target.feedback()) {
        const next = if (now.feedback() < target.feedback()) now.feedback() + 1 else now.feedback() - 1;
        now.dividers = now.dividers & 0xFFFF | @as(u32, next) << 16;
        try write32(card, arc, pll_dividers, now.dividers);
    }
    try stepPostDividers(card, &now, target, .down);
}

fn stepPostDividers(card: anytype, now: *Clock, target: Clock, direction: enum { up, down }) !void {
    for (0..4) |i| {
        const shift: u5 = @intCast(i * 8);
        const want: u8 = @truncate(target.post_dividers >> shift);
        while (true) {
            const have: u8 = @truncate(now.post_dividers >> shift);
            if (direction == .up and have >= want) break;
            if (direction == .down and have <= want) break;
            const next = if (direction == .up) have + 1 else have - 1;
            now.post_dividers = now.post_dividers & ~(@as(u32, 0xFF) << shift) | @as(u32, next) << shift;
            try write32(card, arc, pll_post_dividers, now.post_dividers);
        }
    }
}

/// Starts the tile with the resident loader and waits until its 4 harts are
/// ready. Then `run` can be used again and again. `error.NotReady` leaves the
/// tile out of reset.
pub fn boot(card: anytype, io: std.Io, index: u2) !void {
    const tile = tiles[index];
    const before = try status(card);
    if (before.released(index)) return error.AlreadyStarted;
    // Tiles 2 and 3 have the same card memory, so one loader is all it can hold.
    if (index >= 2 and before.released(index ^ 1)) return error.MemoryInUse;
    try enableCache(card, tile);
    const zero: [4096]u8 = @splat(0);
    var at = protocol.commands;
    while (at < protocol.data_end) : (at += zero.len) try card.write(tile, at, zero[0..@min(zero.len, protocol.data_end - at)]);
    try write(card, index, protocol.code, loader);
    for (0..4) |hart| {
        const vector = reset_vectors + hart * 8;
        try write32(card, tile, vector, @truncate(protocol.code));
        try write32(card, tile, vector + 4, @truncate(protocol.code >> 32));
        if (try read32(card, tile, vector) != @as(u32, @truncate(protocol.code))) return error.EntryNotSet;
        if (try read32(card, tile, vector + 4) != @as(u32, @truncate(protocol.code >> 32))) return error.EntryNotSet;
    }
    try release(card, index, before);

    for (0..4) |hart| {
        const address = protocol.results + hart * @sizeOf(protocol.Result) + @offsetOf(protocol.Result, "ready");
        var tries: usize = 0;
        while (try read32(card, tile, address) != protocol.ready) : (tries += 1) {
            if (tries == 100) return error.NotReady;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    // The values that SiFive gives for the prefetchers.
    for (0..4) |hart| {
        const address = prefetcher + hart * 0x2000;
        try write32(card, tile, address, 0x0001_5811);
        try write32(card, tile, address + 4, 0x0038_C84E);
    }
}

/// Writes `bytes` to the memory of the tile and reads them back.
pub fn write(card: anytype, index: u2, address: u64, bytes: []const u8) !void {
    const tile = tiles[index];
    try card.write(tile, address, bytes);
    var check: [256]u8 = undefined;
    var done: usize = 0;
    while (done < bytes.len) {
        const n = @min(check.len, bytes.len - done);
        try card.read(tile, address + done, check[0..n]);
        if (!std.mem.eql(u8, check[0..n], bytes[done..][0..n])) return error.WriteNotSeen;
        done += n;
    }
}

/// Writes a large image to the card memory of the tile. Only the last word of
/// each part is read back. The memory of the loader and the mailbox is refused.
pub fn load(card: anytype, index: u2, address: u64, bytes: []const u8) !void {
    if (address < dram_cached or address - dram_cached > dram_size) return error.OutOfBounds;
    if (bytes.len > dram_size - (address - dram_cached)) return error.OutOfBounds;
    const end = address + bytes.len;
    if (address < protocol.code + reserved and end > protocol.code) return error.Overlap;
    try card.writeBulk(tiles[index], address, bytes);
}

/// True if the tile runs the loader of this library and no hart has a program,
/// so `run` works without `boot`. Call `powerOn` first.
pub fn idle(card: anytype, index: u2) !bool {
    if (!(try status(card)).released(index)) return false;
    for (0..4) |hart| {
        var result: protocol.Result = undefined;
        try card.read(tiles[index], protocol.results + hart * @sizeOf(protocol.Result), std.mem.asBytes(&result));
        if (result.ready != protocol.ready or result.running != 0) return false;
    }
    return true;
}

pub const Memory = struct {
    /// Card memory from `dram_cached`, coherent with the caches of the harts.
    bytes: []u8,
    window: Device.LargeWindow,
};

/// Maps the card memory of a tile. Call `powerOn` first, and `unmapMemory`
/// before the card closes.
pub fn mapMemory(card: *Device, index: u2) !Memory {
    const window = try card.mapLarge(tiles[index], large_base);
    return .{ .bytes = window.memory[dram_cached - large_base ..], .window = window };
}

pub fn unmapMemory(card: *Device, memory: Memory) void {
    card.unmapLarge(memory.window);
}

/// Makes all of the L3 cache. Only a reset of the card can undo this.
fn enableCache(card: anytype, tile: Coord) !void {
    try write32(card, tile, way_enable, 15);
    if (try read32(card, tile, way_enable) != 15) return error.CacheNotEnabled;
}

/// Releases the tile from reset. The clock is slow for the release and then
/// returns to its rate from before.
fn release(card: anytype, index: u2, before: Status) !void {
    errdefer setClock(card, before.clock) catch {};
    try setClock(card, before.clock.slow());
    // Read again, so that a tile that started in the meantime keeps its bit.
    const reset = (try status(card)).reset;
    try write32(card, arc, reset_register, reset | resetBit(index));
    if (try read32(card, arc, reset_register) & resetBit(index) == 0) return error.NotStarted;
    try setClock(card, before.clock);
}

/// Calls `entry` on one hart of a tile that has the loader. Returns the number
/// of the run for `wait`.
pub fn run(card: anytype, index: u2, hart: u2, entry: u64, arg: u64) !u32 {
    const tile = tiles[index];
    const address = protocol.commands + @as(u64, hart) * @sizeOf(protocol.Command);
    const sequence = try read32(card, tile, address) +% 1;
    var words: [16]u8 = undefined;
    std.mem.writeInt(u64, words[0..8], entry, .little);
    std.mem.writeInt(u64, words[8..16], arg, .little);
    try card.write(tile, address + @offsetOf(protocol.Command, "entry"), &words);
    try write32(card, tile, address, sequence);
    return sequence;
}

/// Waits for the end of the run `sequence`. After `error.Timeout`, `interrupt`
/// ends the program.
pub fn wait(card: anytype, io: std.Io, index: u2, hart: u2, sequence: u32, timeout: std.Io.Duration) !protocol.Result {
    const tile = tiles[index];
    const address = protocol.results + @as(u64, hart) * @sizeOf(protocol.Result);
    const deadline = std.Io.Clock.awake.now(io).addDuration(timeout);
    while (try read32(card, tile, address) != sequence) {
        if (std.Io.Clock.awake.now(io).nanoseconds > deadline.nanoseconds) return error.Timeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    var result: protocol.Result = undefined;
    try card.read(tile, address, std.mem.asBytes(&result));
    return result;
}

/// Ends the program on a hart with a software interrupt. `mhartid` is the number
/// of the hart in its tile.
pub fn interrupt(card: anytype, index: u2, hart: u2) !void {
    try write32(card, tiles[index], protocol.msip + @as(u64, hart) * 4, 1);
}

fn read32(card: anytype, tile: Coord, address: u64) !u32 {
    var bytes: [4]u8 = undefined;
    try card.read(tile, address, &bytes);
    const value = std.mem.readInt(u32, &bytes, .little);
    if (value == 0xFFFF_FFFF) return error.CardLost;
    return value;
}

fn write32(card: anytype, tile: Coord, address: u64, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try card.write(tile, address, &bytes);
}

const Fake = struct {
    reset: u32 = 0xF,
    clock: Clock = .{ .dividers = 64 << 16 | 0x0102, .post_dividers = 0x0101_0101 },
    release_clock: ?Clock = null,

    pub fn read(card: *Fake, tile: Coord, address: u64, buf: []u8) !void {
        std.debug.assert(tile.y == 0);
        std.mem.writeInt(u32, buf[0..4], card.word(address).*, .little);
    }

    pub fn write(card: *Fake, tile: Coord, address: u64, bytes: []const u8) !void {
        std.debug.assert(tile.y == 0);
        const value = std.mem.readInt(u32, bytes[0..4], .little);
        const target = card.word(address);
        if (address == pll_dividers) {
            try std.testing.expectEqual(target.* & 0xFFFF, value & 0xFFFF);
            try std.testing.expectEqual(1, @abs(@as(i64, target.* >> 16) - @as(i64, value >> 16)));
        }
        if (address == pll_post_dividers) {
            var steps: u32 = 0;
            for (0..4) |i| steps += @abs(@as(i32, @as(u8, @truncate(target.* >> @intCast(i * 8)))) - @as(u8, @truncate(value >> @intCast(i * 8))));
            try std.testing.expectEqual(1, steps);
        }
        if (address == reset_register) card.release_clock = card.clock;
        target.* = value;
    }

    fn word(card: *Fake, address: u64) *u32 {
        return switch (address) {
            reset_register => &card.reset,
            pll_dividers => &card.clock.dividers,
            pll_post_dividers => &card.clock.post_dividers,
            else => unreachable,
        };
    }
};

test "a tile is released at a slow clock and the clock returns" {
    var card: Fake = .{};
    const before = card.clock;
    try release(&card, 0, try status(&card));
    try std.testing.expectEqual(0xF | resetBit(0), card.reset);
    try std.testing.expectEqual(before.slow(), card.release_clock.?);
    try std.testing.expectEqual(before, card.clock);
}

test "no write after a register that is not a clock" {
    var card: Fake = .{ .clock = .{ .dividers = 0, .post_dividers = 0 } };
    try std.testing.expectError(error.UnexpectedRegister, status(&card));
}

test "an image does not reach the loader or leave the card memory" {
    const Card = struct {
        writes: usize = 0,

        pub fn writeBulk(card: *@This(), _: Coord, _: u64, _: []const u8) !void {
            card.writes += 1;
        }
    };
    var card: Card = .{};
    const bytes: [16]u8 = @splat(0);
    try load(&card, 0, dram_cached, &bytes);
    try load(&card, 0, protocol.code - bytes.len, &bytes);
    try load(&card, 0, protocol.code + reserved, &bytes);
    try std.testing.expectError(error.Overlap, load(&card, 0, protocol.code - 8, &bytes));
    try std.testing.expectError(error.Overlap, load(&card, 0, protocol.code + reserved - 8, &bytes));
    try std.testing.expectError(error.OutOfBounds, load(&card, 0, dram, &bytes));
    try std.testing.expectError(error.OutOfBounds, load(&card, 0, dram_cached + dram_size - 8, &bytes));
    try std.testing.expectEqual(3, card.writes);
}

test "a tile is idle only if it left reset and each hart waits" {
    const Card = struct {
        reset: u32 = 0xF | resetBit(0),
        results: [4]protocol.Result = @splat(std.mem.zeroes(protocol.Result)),

        pub fn read(card: *@This(), tile: Coord, address: u64, buf: []u8) !void {
            if (tile.y != 0) {
                const hart = (address - protocol.results) / @sizeOf(protocol.Result);
                @memcpy(buf, std.mem.asBytes(&card.results[@intCast(hart)]));
                return;
            }
            const value: u32 = switch (address) {
                reset_register => card.reset,
                pll_dividers => 64 << 16,
                else => 0,
            };
            std.mem.writeInt(u32, buf[0..4], value, .little);
        }
    };
    var card: Card = .{};
    for (&card.results) |*result| result.ready = protocol.ready;
    try std.testing.expect(try idle(&card, 0));
    try std.testing.expect(!try idle(&card, 1));
    card.results[3].running = 1 << 32;
    try std.testing.expect(!try idle(&card, 0));
    card.results[3] = std.mem.zeroes(protocol.Result);
    try std.testing.expect(!try idle(&card, 0));
}
