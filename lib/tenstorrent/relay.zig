//! Lets compute tiles send to another card over an Ethernet link. The second
//! core of an Ethernet tile runs the relay. Run it at both ends of the link.
//!
//! To send, a tile writes data to the buffer of a slot, then one 16 byte
//! `Request` with a new sequence number. The relay sends the data and then a
//! flag of 16 bytes that starts with the sequence number. A request with length
//! 0 sends the flag only.
//!
//! The receiver reads the flag from its Ethernet tile. It then waits until
//! `pending_writes` of all three receive queues read 0, and only then reads the
//! data. It tells the sender with a flag only request.
//!
//! The sender must not change a buffer before the receiver has told it that the
//! data is there. The link sends from the buffer again after a lost packet.

const std = @import("std");
const ethernet = @import("ethernet.zig");
const elf = @import("elf.zig");
const Program = @import("Program.zig");
const Coord = @import("blackhole.zig").Coord;

pub const slot_count = 8;
pub const buffer_size = 16 * 1024;
/// The lowest address at the other end that a request can name. The addresses
/// from here to `buffers` are free for flags.
pub const first_address = 0x14000;
pub const buffers = 0x20000;
/// Data that arrives can use the addresses from here to `ethernet.l1_end`.
pub const receive_area = buffers + slot_count * buffer_size;
const requests = 0x11000;
const request_stride = 32;

/// The count of writes from the link that are not in memory yet.
pub const pending_writes = [3]u32{ 0xFFB9_4050, 0xFFB9_5050, 0xFFB9_6050 };

pub const Request = extern struct {
    /// A multiple of 16, at most `buffer_size`.
    len: u32,
    /// Where the data goes at the other end. A multiple of 16.
    data: u32,
    /// Where the flag goes at the other end. A multiple of 16.
    flag: u32,
    /// From 1 to 0x7FFF_FFFF, and not the number of the request before.
    sequence: u32,
};

pub fn requestAddress(slot: u3) u32 {
    return requests + @as(u32, slot) * request_stride;
}

/// The relay writes the sequence number here when the link has the request.
/// Bit 31 shows a request that it did not accept.
pub fn statusAddress(slot: u3) u32 {
    return requestAddress(slot) + @sizeOf(Request);
}

pub fn bufferAddress(slot: u3) u32 {
    return buffers + @as(u32, slot) * buffer_size;
}

/// Loads the relay and clears the slots. The core stays in reset. Then call
/// `Device.holdEthernetOnClose` and `ethernet.start`.
pub fn load(card: anytype, tile: Coord) !void {
    var segments: [Program.max_segments]Program.Segment = undefined;
    try ethernet.load(card, tile, try elf.image(@embedFile("relay_elf"), &segments));
    const empty: [slot_count * request_stride]u8 = @splat(0);
    try card.write(tile, requests, &empty);
}

comptime {
    std.debug.assert(@sizeOf(Request) == 16);
    std.debug.assert(receive_area < ethernet.l1_end);
}

test "the slots do not overlap" {
    try std.testing.expectEqual(0x11020, requestAddress(1));
    try std.testing.expectEqual(0x11010, statusAddress(0));
    try std.testing.expectEqual(0x24000, bufferAddress(1));
    try std.testing.expectEqual(0x40000, receive_area);
}
