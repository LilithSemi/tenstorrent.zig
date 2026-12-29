const std = @import("std");
const blackhole = @import("blackhole.zig");
const Program = @import("Program.zig");
const Coord = blackhole.Coord;

pub const done_success = 1;

/// A read from a card with no link returns this value.
const lost = 0xFFFF_FFFF;

pub const Failure = struct { tile: Coord, code: u32 };

pub fn Launcher(comptime Card: type) type {
    return struct {
        const Self = @This();

        card: *Card,
        tiles: []const Coord,
        args_address: u32,
        args_size_max: u32,
        done_address: u32,
        release_mask: u32,
        /// The number of leading tiles that reported success in this run.
        finished: usize = 0,
        started: bool = false,
        failure: ?Failure = null,
        card_lost: bool = false,
        /// The soft reset registers as they were before the first stop.
        resets: [blackhole.tensix_tiles.len]u32 = @splat(0),

        pub fn load(card: *Card, tiles: []const Coord, program: *const Program) !Self {
            try program.check();
            if (tiles.len > blackhole.tensix_tiles.len) return error.TooManyTiles;
            // Its reset value stops the link core of an Ethernet tile.
            for (tiles) |tile| if (!blackhole.isTensix(tile)) return error.NotTensix;
            var self: Self = .{
                .card = card,
                .tiles = tiles,
                .args_address = program.args_address,
                .args_size_max = program.args_size_max,
                .done_address = program.done_address,
                .release_mask = 0,
            };
            for (std.enums.values(blackhole.Core)) |core| {
                if (program.image(core) != null) self.release_mask |= core.resetBit();
            }
            for (tiles, self.resets[0..tiles.len]) |tile, *value| value.* = try self.read32(tile, blackhole.reg.soft_reset);
            try self.stop();
            for (tiles) |tile| try self.loadTile(tile, program);
            return self;
        }

        fn loadTile(self: *Self, tile: Coord, program: *const Program) !void {
            var override: u32 = 0;
            for (std.enums.values(blackhole.Core)) |core| {
                const img = program.image(core) orelse continue;
                for (img.segments) |segment| try self.card.write(tile, segment.address, segment.bytes);
                switch (core) {
                    .brisc => for (blackhole.jumpTo(img.entry), 0..) |word, i| {
                        try self.write32(tile, i * 4, word);
                    },
                    .trisc0, .trisc1, .trisc2 => {
                        const index = @backingInt(core) - @backingInt(blackhole.Core.trisc0);
                        try self.write32(tile, blackhole.reg.trisc0_reset_pc + 4 * @as(u64, index), img.entry);
                        override |= @as(u32, 1) << @intCast(index);
                    },
                    .ncrisc => {
                        try self.write32(tile, blackhole.reg.ncrisc_reset_pc, img.entry);
                        try self.write32(tile, blackhole.reg.ncrisc_reset_pc_override, 1);
                    },
                }
            }
            if (override != 0) try self.write32(tile, blackhole.reg.trisc_reset_pc_override, override);
        }

        /// Holds the five cores of each tile in reset. It writes all tiles before
        /// it reads, so the host does not read from the on-chip network while
        /// tiles run. A failure on one tile does not skip the other tiles. A card
        /// that is found lost gets no more writes.
        pub fn stop(self: *Self) !void {
            if (self.card_lost) return error.CardLost;
            var result: @TypeOf(self.write32(self.tiles[0], 0, 0)) = {};
            for (self.tiles, self.resets[0..self.tiles.len]) |tile, value| {
                self.write32(tile, blackhole.reg.soft_reset, value | blackhole.core_reset_mask) catch |err| {
                    if (result) |_| result = err else |_| {}
                };
            }
            var running = false;
            for (self.tiles) |tile| {
                const value = try self.read32(tile, blackhole.reg.soft_reset);
                if (value & blackhole.core_reset_mask != blackhole.core_reset_mask) running = true;
            }
            try result;
            if (running) return error.NotStopped;
        }

        pub fn start(self: *Self, args: []const []const u8) !void {
            if (args.len != 0 and args.len != self.tiles.len) return error.ArgumentCount;
            for (args) |a| if (a.len > self.args_size_max) return error.ArgumentsTooLarge;
            self.failure = null;
            self.finished = 0;
            self.started = false;
            try self.stop();
            for (self.tiles, 0..) |tile, i| {
                if (args.len != 0) try self.card.write(tile, self.args_address, args[i]);
                try self.write32(tile, self.done_address, 0);
                _ = try self.read32(tile, self.done_address);
            }
            self.release() catch |err| return self.abort(err);
            self.started = true;
        }

        /// It reads all registers before the first write, so the host does not
        /// read from the on-chip network while tiles run.
        fn release(self: *Self) !void {
            var values: [blackhole.tensix_tiles.len]u32 = undefined;
            for (self.tiles, values[0..self.tiles.len]) |tile, *value| {
                value.* = try self.read32(tile, blackhole.reg.soft_reset);
            }
            for (self.tiles, values[0..self.tiles.len]) |tile, value| {
                try self.write32(tile, blackhole.reg.soft_reset, value & ~self.release_mask);
            }
        }

        /// Stops the cores after a failure, if the card can still take a write.
        fn abort(self: *Self, err: anytype) @TypeOf(err) {
            if (err != error.CardLost) self.stop() catch {};
            return err;
        }

        /// True when all tiles report success. The cores are then in reset.
        pub fn poll(self: *Self) !bool {
            if (!self.started) return error.NotStarted;
            while (self.finished < self.tiles.len) : (self.finished += 1) {
                const tile = self.tiles[self.finished];
                const code = try self.readDone(tile);
                if (code == 0) return false;
                if (code != done_success) {
                    self.failure = .{ .tile = tile, .code = code };
                    try self.stop();
                    return error.ProgramFailed;
                }
            }
            try self.stop();
            return true;
        }

        pub fn wait(self: *Self, io: std.Io, timeout: std.Io.Duration) !void {
            self.waitDone(io, timeout) catch |err| return self.abort(err);
        }

        fn waitDone(self: *Self, io: std.Io, timeout: std.Io.Duration) !void {
            const begin = std.Io.Clock.awake.now(io);
            // The polls use the on-chip network, which the cores also use.
            var pause: std.Io.Duration = .fromMicroseconds(20);
            while (!try self.poll()) {
                const elapsed = begin.durationTo(std.Io.Clock.awake.now(io));
                if (elapsed.toNanoseconds() >= timeout.toNanoseconds()) {
                    for (self.tiles[self.finished..]) |tile| {
                        if (try self.readDone(tile) != 0) continue;
                        self.failure = .{ .tile = tile, .code = 0 };
                        try self.stop();
                        return error.Timeout;
                    }
                    // All tiles finished after the last poll.
                    continue;
                }
                try std.Io.sleep(io, pause, .awake);
                pause = .fromNanoseconds(@min(pause.toNanoseconds() * 2, std.time.ns_per_ms));
            }
        }

        fn write32(self: *Self, tile: Coord, address: u64, value: u32) !void {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, value, .little);
            try self.card.write(tile, address, &bytes);
        }

        /// The program writes the done word, so all ones can be its failure code.
        fn readDone(self: *Self, tile: Coord) !u32 {
            var bytes: [4]u8 = undefined;
            try self.card.read(tile, self.done_address, &bytes);
            const value = std.mem.readInt(u32, &bytes, .little);
            // This fails if the card is lost.
            if (value == lost) _ = try self.read32(tile, blackhole.reg.soft_reset);
            return value;
        }

        /// Only for registers that are never all ones.
        fn read32(self: *Self, tile: Coord, address: u64) !u32 {
            var bytes: [4]u8 = undefined;
            try self.card.read(tile, address, &bytes);
            const value = std.mem.readInt(u32, &bytes, .little);
            if (value == lost) {
                self.card_lost = true;
                return error.CardLost;
            }
            return value;
        }
    };
}

/// It records the order of register and memory writes. All tiles share the memory.
/// The soft reset registers are for the tiles at y = 2 and y = 3.
const FakeCard = struct {
    l1: [0x40000]u8 = @splat(0),
    soft_reset: [2]u32 = @splat(0x47800),
    done_on_release: u32 = 1,
    released: u32 = 0,
    jump_written_before_release: bool = false,
    args_at_release: [4]u8 = @splat(0),
    done_at_release: ?u32 = null,
    writes: usize = 0,
    done_reads: usize = 0,
    reads_after_release: usize = 0,
    reads_while_running: usize = 0,
    /// The done word of this tile stays 0.
    pending: ?Coord = null,
    /// The number of done word reads that give 0 before the true value.
    late_reads: usize = 0,
    fault: ?Fault = null,

    /// Makes one access fail, after `skip` accesses that match.
    const Fault = struct {
        op: Op,
        tile: Coord,
        address: u64,
        skip: usize = 0,
    };
    const Op = enum { read, write };

    fn inject(card: *FakeCard, op: Op, tile: Coord, address: u64) !void {
        const fault = if (card.fault) |*f| f else return;
        if (fault.op != op or fault.tile.y != tile.y or fault.address != address) return;
        if (fault.skip != 0) {
            fault.skip -= 1;
            return;
        }
        card.fault = null;
        return error.Injected;
    }

    fn write(card: *FakeCard, tile: Coord, address: u64, bytes: []const u8) !void {
        try card.inject(.write, tile, address);
        card.writes += 1;
        if (address == blackhole.reg.soft_reset and card.soft_reset[tile.y - 2] == lost) return;
        if (address == blackhole.reg.soft_reset) {
            const value = std.mem.readInt(u32, bytes[0..4], .little);
            const freed = card.soft_reset[tile.y - 2] & ~value;
            card.soft_reset[tile.y - 2] = value;
            if (freed != 0) {
                card.released = freed;
                card.jump_written_before_release = std.mem.readInt(u32, card.l1[4..8], .little) != 0;
                card.args_at_release = card.l1[0x29000..0x29004].*;
                card.done_at_release = std.mem.readInt(u32, card.l1[0x2A000..][0..4], .little);
                std.mem.writeInt(u32, card.l1[0x2A000..][0..4], card.done_on_release, .little);
            }
        } else if (address < card.l1.len) {
            @memcpy(card.l1[@intCast(address)..][0..bytes.len], bytes);
        }
    }

    fn read(card: *FakeCard, tile: Coord, address: u64, buf: []u8) !void {
        try card.inject(.read, tile, address);
        if (card.released != 0) card.reads_after_release += 1;
        const running = card.released != 0 and (card.soft_reset[0] & card.soft_reset[1] & (1 << 11)) == 0;
        if (address == blackhole.reg.soft_reset and running) card.reads_while_running += 1;
        if (address == blackhole.reg.soft_reset) {
            std.mem.writeInt(u32, buf[0..4], card.soft_reset[tile.y - 2], .little);
            return;
        }
        if (address == 0x2A000) {
            card.done_reads += 1;
            if (card.pending) |p| if (p.x == tile.x and p.y == tile.y) return @memset(buf, 0);
            if (card.late_reads != 0) {
                card.late_reads -= 1;
                return @memset(buf, 0);
            }
        }
        @memcpy(buf, card.l1[@intCast(address)..][0..buf.len]);
    }
};
const test_code = [_]u8{ 0x6F, 0, 0, 0 };
const test_program: Program = .{
    .brisc = .{ .entry = 0x1000, .segments = &.{.{ .address = 0x1000, .bytes = &test_code }} },
    .args_address = 0x29000,
    .args_size_max = 8,
    .done_address = 0x2A000,
};
const one_tile = [_]Coord{.{ .x = 1, .y = 2 }};
const two_tiles = [_]Coord{ .{ .x = 1, .y = 2 }, .{ .x = 1, .y = 3 } };

test "a tile that is not a compute tile is rejected before any write" {
    var card: FakeCard = .{};
    const eth = [_]Coord{blackhole.eth_tiles[0]};
    try std.testing.expectError(error.NotTensix, Launcher(FakeCard).load(&card, &eth, &test_program));
    try std.testing.expectEqual(0, card.writes);
}

test "start reads no register after the first release" {
    var card: FakeCard = .{ .done_on_release = 0 };
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    try launcher.start(&.{});
    try std.testing.expectEqual(0, card.reads_after_release);
}

test "start releases only cores with an image, after the code is in place" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    std.mem.writeInt(u32, card.l1[0x2A000..][0..4], 7, .little);
    try launcher.start(&.{"abcd"});
    try std.testing.expectEqual(@as(u32, 1 << 11), card.released);
    try std.testing.expect(card.jump_written_before_release);
    try std.testing.expectEqualStrings("abcd", &card.args_at_release);
    try std.testing.expectEqual(0, card.done_at_release);
    try std.testing.expect(try launcher.poll());
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "a failure code gives the tile and puts the cores in reset" {
    var card: FakeCard = .{ .done_on_release = 7 };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    try std.testing.expectError(error.ProgramFailed, launcher.poll());
    try std.testing.expectEqual(@as(u32, 7), launcher.failure.?.code);
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "no done word before the time limit is a timeout" {
    var card: FakeCard = .{ .done_on_release = 0 };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    try std.testing.expectError(error.Timeout, launcher.wait(std.testing.io, .fromMilliseconds(1)));
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "too many argument bytes fail before a release" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try std.testing.expectError(error.ArgumentsTooLarge, launcher.start(&.{"123456789"}));
    try std.testing.expectEqual(@as(u32, 0), card.released);
}

test "an all ones done word from a sane card is a failure code and stops the cores" {
    var card: FakeCard = .{ .done_on_release = lost };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    try std.testing.expectError(error.ProgramFailed, launcher.poll());
    try std.testing.expectEqual(lost, launcher.failure.?.code);
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "an all ones done word and register is a lost card" {
    var card: FakeCard = .{ .done_on_release = lost };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    card.soft_reset = @splat(lost);
    const writes = card.writes;
    try std.testing.expectError(error.CardLost, launcher.poll());
    try std.testing.expectError(error.CardLost, launcher.wait(std.testing.io, .fromMilliseconds(1)));
    try std.testing.expectEqual(null, launcher.failure);
    try std.testing.expectEqual(writes, card.writes);
}

test "a lost card gets no writes after the access that finds it" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    try launcher.start(&.{});
    card.soft_reset = @splat(lost);
    try std.testing.expectError(error.CardLost, launcher.stop());
    const writes = card.writes;
    try std.testing.expectError(error.CardLost, launcher.poll());
    try std.testing.expectError(error.CardLost, launcher.stop());
    try std.testing.expectError(error.CardLost, launcher.start(&.{}));
    try std.testing.expectError(error.CardLost, Launcher(FakeCard).load(&card, &two_tiles, &test_program));
    try std.testing.expectEqual(writes, card.writes);
}

test "poll reads a tile no more after it reports success" {
    var card: FakeCard = .{ .pending = two_tiles[1] };
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    try launcher.start(&.{});
    try std.testing.expect(!try launcher.poll());
    try std.testing.expectEqual(1, launcher.finished);
    const reads = card.done_reads;
    card.pending = null;
    try std.testing.expect(try launcher.poll());
    try std.testing.expectEqual(reads + 1, card.done_reads);
    try launcher.start(&.{});
    try std.testing.expectEqual(0, launcher.finished);
}

test "a failed poll in wait puts the cores in reset" {
    var card: FakeCard = .{ .done_on_release = 0 };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    card.fault = .{ .op = .read, .tile = one_tile[0], .address = 0x2A000 };
    try std.testing.expectError(error.Injected, launcher.wait(std.testing.io, .fromSeconds(1)));
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

fn failSleep(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
    return error.Canceled;
}

test "a failed sleep in wait puts the cores in reset" {
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = failSleep;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var card: FakeCard = .{ .done_on_release = 0 };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    try std.testing.expectError(error.Canceled, launcher.wait(io, .fromSeconds(1)));
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "a failed release puts all cores in reset" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    // The first write to this register is from the stop in `start`.
    card.fault = .{ .op = .write, .tile = two_tiles[1], .address = blackhole.reg.soft_reset, .skip = 1 };
    try std.testing.expectError(error.Injected, launcher.start(&.{}));
    try std.testing.expectEqual(1 << 11, card.released);
    try std.testing.expectEqual(@as([2]u32, @splat(blackhole.core_reset_mask)), card.soft_reset);
    try std.testing.expectError(error.NotStarted, launcher.poll());
}

test "stop reads no register before all tiles are in reset" {
    var card: FakeCard = .{ .done_on_release = 0 };
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    try launcher.start(&.{});
    try launcher.stop();
    try std.testing.expectEqual(0, card.reads_while_running);
}

test "stop tries all tiles and returns the first error" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &two_tiles, &test_program);
    try launcher.start(&.{});
    card.fault = .{ .op = .write, .tile = two_tiles[0], .address = blackhole.reg.soft_reset };
    try std.testing.expectError(error.Injected, launcher.stop());
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[1]);
}

test "a done word of an earlier run is not success before a start" {
    var card: FakeCard = .{};
    std.mem.writeInt(u32, card.l1[0x2A000..][0..4], done_success, .little);
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try std.testing.expectError(error.NotStarted, launcher.poll());
    try std.testing.expectError(error.NotStarted, launcher.wait(std.testing.io, .fromMilliseconds(1)));
}

test "tiles that finish at the time limit are a success" {
    var card: FakeCard = .{};
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    card.late_reads = 1;
    try launcher.wait(std.testing.io, .zero);
    try std.testing.expectEqual(null, launcher.failure);
    try std.testing.expectEqual(blackhole.core_reset_mask, card.soft_reset[0]);
}

test "a failure code that arrives at the time limit is a program failure" {
    var card: FakeCard = .{ .done_on_release = 7 };
    var launcher = try Launcher(FakeCard).load(&card, &one_tile, &test_program);
    try launcher.start(&.{});
    card.late_reads = 1;
    try std.testing.expectError(error.ProgramFailed, launcher.wait(std.testing.io, .zero));
    try std.testing.expectEqual(@as(u32, 7), launcher.failure.?.code);
}
