const std = @import("std");
const mmio = @import("mmio.zig");
const blackhole = @import("blackhole.zig");
const transport = @import("transport.zig");
const types = transport.types;
const Coord = blackhole.Coord;
const window_size = types.window_size;

/// The device of this machine. There is a transport for Linux only, so it does
/// not compile for other targets yet.
pub const Device = DeviceOn(transport.Transport);

/// A device behind any transport, see `sim.zig` for a second one.
pub fn DeviceOn(comptime Transport: type) type {
    return struct {
        const Self = @This();

        /// What reaches the card.
        t: Transport,

        pub const Error = Transport.Error;
        pub const OpenError = Transport.OpenError;
        pub const Order = types.Order;
        pub const HostBuffer = types.HostBuffer;
        pub const LargeWindow = types.LargeWindow;
        pub const Clock = types.Clock;

        /// For the cards of this machine. `sim.Simulator.open` gives a simulated one.
        pub fn open(index: u8) OpenError!Self {
            return .{ .t = try Transport.open(index) };
        }

        pub fn close(device: *Self) void {
            device.t.close();
            device.* = undefined;
        }

        pub fn isP150a(device: *const Self) bool {
            return device.t.isP150a();
        }

        /// Claims the card for this `Device` until `close`, also after a crash. Another
        /// program that calls `claim` on the same card gets `error.CardInUse`. It does
        /// not stop a program that does not call it.
        pub fn claim(device: *Self) error{ CardInUse, Unexpected }!void {
            return device.t.claim();
        }

        /// Enables the compute tiles and card memory until `close`.
        pub fn powerOn(device: *Self) (Error || error{NotP150a})!void {
            return device.t.powerOn();
        }

        /// Asks for a clock until the next call or `close`. A card starts at `.low`.
        /// The driver gives the full clock while any open file of the card asks for it.
        /// Call `powerOn` first.
        pub fn setClock(device: *Self, clock: Clock) (Error || error{NotPowered})!void {
            return device.t.setClock(clock);
        }

        /// The driver holds the five cores of `tile` in reset when the card closes, also
        /// after a crash. Call `powerOn` first.
        pub fn holdCoresOnClose(device: *Self, tile: Coord) (Error || error{NotPowered})!void {
            return device.t.holdCoresOnClose(tile);
        }

        /// As `holdCoresOnClose`, for the second core of an Ethernet tile.
        pub fn holdEthernetOnClose(device: *Self, tile: Coord) !void {
            if (!blackhole.isEthernet(tile)) return error.NotEthernet;
            var bytes: [4]u8 = undefined;
            try device.read(tile, blackhole.reg.soft_reset, &bytes);
            const value = std.mem.readInt(u32, &bytes, .little);
            // The driver writes the whole register, so the link core bit must be clear.
            if (value & blackhole.eth_core0_reset != 0) return error.LinkCoreHeld;
            try device.t.addHold(tile, value | blackhole.eth_core1_reset);
        }

        /// Gives zeroed host memory of at least `size` bytes, pinned for the card. Each
        /// buffer takes one of 16 translation regions. Without an IOMMU the kernel can
        /// refuse a buffer of more than one page.
        pub fn allocHost(device: *Self, size: usize) Error!HostBuffer {
            return device.t.allocHost(size);
        }

        /// Stop all cores that use `buffer` first. A core that runs can write to the
        /// address after this.
        pub fn freeHost(device: *Self, buffer: HostBuffer) Error!void {
            return device.t.freeHost(buffer);
        }

        /// Pins the buffer of another card for this card, so that the tiles of both use
        /// the same memory. Each card gets its own `noc_address`. `bytes` must be whole
        /// pages.
        pub fn mapHost(device: *Self, bytes: []align(std.heap.page_size_min) u8) Error!HostBuffer {
            return device.t.mapHost(bytes);
        }

        /// The reverse of `mapHost`. It does not free the memory. Stop the cores of this
        /// card that use it first.
        pub fn unmapHost(device: *Self, buffer: HostBuffer) Error!void {
            return device.t.unmapHost(buffer);
        }

        /// Lets the tiles of this card write to `tile` of the card `far`. The result is
        /// the address of `address` at `blackhole.pcie_tile` of this card. It is good to
        /// the end of its 2 MiB block. Close this card before `far`: a window of a
        /// closed card can point to a new target while this card still writes.
        /// Before a flag, read 4 bytes of the data back through its address.
        pub fn mapPeer(device: *Self, far: *Self, tile: Coord, address: u64) (Error || error{NotPowered})!u64 {
            return device.t.mapPeer(&far.t, tile, address);
        }

        /// Maps the 4 GiB of a tile from `address`, which is a multiple of 4 GiB.
        /// Writes are combined and have no order until a `fence`. Reads are slow.
        pub fn mapLarge(device: *Self, tile: Coord, address: u64) (Error || error{ NotPowered, Unaligned })!LargeWindow {
            return device.t.mapLarge(tile, address);
        }

        /// Call this before `close`, which does not end the mapping.
        pub fn unmapLarge(device: *Self, large: LargeWindow) void {
            device.t.unmapLarge(large);
        }

        /// A compute tile needs `powerOn` first. An access to a tile with no clock can
        /// take down the PCIe link.
        pub fn write(device: *Self, tile: Coord, address: u64, bytes: []const u8) (Error || error{NotPowered})!void {
            try device.t.checkPower(tile);
            var done: usize = 0;
            while (done < bytes.len) {
                const at = try device.t.map(tile, address + done);
                const n = @min(bytes.len - done, window_size - at.offset);
                device.t.writeWindow(@ptrCast(at.memory), at.offset, bytes[done..][0..n]);
                done += n;
            }
        }

        pub fn read(device: *Self, tile: Coord, address: u64, buf: []u8) (Error || error{NotPowered})!void {
            try device.t.checkPower(tile);
            var done: usize = 0;
            while (done < buf.len) {
                const at = try device.t.map(tile, address + done);
                const n = @min(buf.len - done, window_size - at.offset);
                device.t.readWindow(@ptrCast(at.memory), at.offset, buf[done..][0..n]);
                done += n;
            }
        }

        /// A faster `write`, for card and tile memory. The last word is read back, so the
        /// card has the data on return if it keeps the writes in order. They share one
        /// virtual channel for that, but the hardware documents give no promise.
        pub fn writeBulk(device: *Self, tile: Coord, address: u64, bytes: []const u8) (Error || error{ CardLost, NotPowered, WriteNotSeen })!void {
            try device.t.checkPower(tile);
            const parts = mmio.split(address, bytes.len);
            try device.writeConfirmed(tile, address, bytes[0..parts.head]);
            const body = bytes[parts.head..][0..parts.body];
            var done: usize = 0;
            while (done < body.len) {
                const at = try device.t.bulkMap(tile, address + parts.head + done);
                const n = @min(body.len - done, window_size - at.offset);
                device.t.writeVectors(@ptrCast(at.memory), at.offset, body[done..][0..n]);
                // The read pushes the writes to the card before the window can move.
                device.t.fence();
                try device.checkReadBack(device.t.readWord(@ptrCast(at.memory), (at.offset + n) / 4 - 1), 0, body[done..][n - 4 .. n]);
                done += n;
            }
            const tail = parts.head + parts.body;
            try device.writeConfirmed(tile, address + tail, bytes[tail..]);
        }

        /// Writes `bytes` to the same tile memory address of all `blackhole.tensix_tiles`.
        /// `address` and `bytes.len` are multiples of 4. With `.ordered`, a tile gets the
        /// data of one `.ordered` call before the data of the next, so a start word can
        /// go in a second call. A `.posted` call has no order with any other write.
        /// Host memory writes before the call are visible to a tile that sees its data.
        /// Writes through `write` have no order with these. The call does not read the
        /// card, so it does not detect a lost card.
        pub fn writeAll(device: *Self, address: u64, bytes: []const u8, order: Order) (Error || error{ NotPowered, Unaligned, OutOfBounds })!void {
            // A tile with no clock stops a multicast, and then only a reset helps.
            try device.t.checkMulticast();
            if (address % 4 != 0 or bytes.len % 4 != 0) return error.Unaligned;
            if (address > blackhole.l1_size or bytes.len > blackhole.l1_size - address) return error.OutOfBounds;
            const parts = mmio.split(address, bytes.len);
            const body = parts.head;
            const tail = parts.head + parts.body;
            const at: usize = @intCast(address);
            // All windows first, so a failure does not leave half of the tiles with data.
            var windows: [blackhole.tensix_rectangles.len][*]align(std.heap.page_size_min) u8 = undefined;
            for (&windows, 0..) |*cast, i| cast.* = try device.t.castWindow(order, i);
            // Earlier stores, such as data in a host buffer, must be visible before the
            // tiles see this write.
            device.t.fence();
            for (windows) |cast| {
                device.t.writeWindow(@ptrCast(cast), at, bytes[0..body]);
                device.t.writeVectors(@ptrCast(cast), at + body, bytes[body..tail]);
                device.t.writeWindow(@ptrCast(cast), at + tail, bytes[tail..]);
            }
            device.t.fence();
        }

        /// `write`, then a read of the last word to make sure that it is in the card.
        fn writeConfirmed(device: *Self, tile: Coord, address: u64, bytes: []const u8) (Error || error{ CardLost, NotPowered, WriteNotSeen })!void {
            if (bytes.len == 0) return;
            try device.write(tile, address, bytes);
            const last = std.mem.alignBackward(u64, address + bytes.len - 1, 4);
            var word: [4]u8 = undefined;
            try device.read(tile, last, &word);
            const written = bytes[@intCast(@max(last, address) - address)..];
            try device.checkReadBack(word, @intCast(@max(last, address) - last), written);
        }

        fn checkReadBack(device: *Self, word: [4]u8, skip: usize, written: []const u8) (Error || error{ CardLost, NotPowered, WriteNotSeen })!void {
            const all_ones = std.mem.allEqual(u8, &word, 0xFF);
            if (!mmio.matches(word, skip, written)) return if (all_ones) error.CardLost else error.WriteNotSeen;
            if (!all_ones) return;
            // The data was all ones too. An Ethernet tile needs no power for this read.
            var id: [4]u8 = undefined;
            try device.read(blackhole.eth_tiles[0], blackhole.reg.noc_id_logical, &id);
            if (std.mem.allEqual(u8, &id, 0xFF)) return error.CardLost;
        }
    };
}

test {
    std.testing.refAllDecls(Device);
}

test "a tile with a clock to vote for gets no access before powerOn" {
    var device: Device = .{ .t = .{ .fd = -1, .info = .{}, .window_id = 0, .window = undefined } };
    var bytes: [4]u8 = @splat(0);
    const tile = blackhole.tensix_tiles[0];
    try std.testing.expectError(error.NotPowered, device.read(tile, 0, &bytes));
    try std.testing.expectError(error.NotPowered, device.write(tile, 0, &bytes));
    try std.testing.expectError(error.NotPowered, device.holdCoresOnClose(tile));
    try std.testing.expectError(error.NotPowered, device.setClock(.full));
    for (blackhole.l2cpu_tiles) |big| try std.testing.expectError(error.NotPowered, device.read(big, 0, &bytes));
    try std.testing.expectError(error.NotPowered, device.writeBulk(tile, 0, &bytes));
}
