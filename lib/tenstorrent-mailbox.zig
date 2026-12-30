//! The card memory that a virtual machine monitor on the host shares with the M
//! mode firmware of its guest on an L2CPU tile. The host runs the devices of the
//! guest, and the firmware sends each access to them through this memory.
//!
//! Both sides use `address`, which is past the caches. Each field has one writer.
//! The writer orders its data before the counter or the sequence that makes the
//! data valid. The firmware uses `fence` for this.
//!
//! Before each start, the host writes zero to the whole mailbox, then `version`
//! and `magic`. Firmware that does not find them jumps to `loader`.
//!
//! The host sends a hart a software interrupt after it changes `stop` or the
//! `external` of the hart, and after it puts bytes in `input`.

const std = @import("std");

pub const address: u64 = 0x0000_3000_0000 + 0x0F10_0000;
/// The part of the card memory from `address` that the guest must not use.
pub const size = 1 << 20;
/// The resident loader. A hart that stops jumps here in M mode.
pub const loader: u64 = 0x4000_3000_0000 + 0x0F00_0000;
pub const magic: u32 = 0x584F_424D;
pub const version: u32 = 1;
/// The hart numbers are 0 to 3.
pub const harts = 4;

/// What the firmware on a hart does.
pub const State = enum(u32) {
    /// The firmware did not start.
    off,
    running,
    /// The hart jumps to `loader` because of `stop`.
    stopped,
    /// The guest asked for this.
    shutdown,
    reboot,
    /// The firmware failed. The `fault_` fields tell where.
    failed,
    _,
};

/// What the firmware of one hart writes. For an access of the guest to a device,
/// it writes the other fields and then a new `sequence`, and waits for the same
/// number in `Reply`. The host reads `sequence` first.
pub const Request = extern struct {
    sequence: u32,
    write: u32,
    /// 1, 2, 4 or 8 bytes.
    bytes: u32,
    state: State,
    address: u64,
    /// The value of a write.
    data: u64,
    fault_cause: u64,
    fault_pc: u64,
    fault_value: u64,
    reserved: u64,
};

/// The host writes a `sequence` last.
pub const Reply = extern struct {
    sequence: u32,
    /// Not zero gives the guest an access fault.
    fault: u32,
    /// The value of a read.
    data: u64,
    /// The level of the supervisor external interrupt of this hart, which is the
    /// S mode context of the hart in the interrupt controller. The firmware also
    /// reads it after each access.
    external: u32,
    _: u32,
    reserved: [5]u64,
};

/// Bytes in one direction. `head` counts the bytes that went in and `tail` the
/// bytes that came out. Both wrap, and byte `n` is at `data[n % len]`. The
/// writer keeps `head -% tail <= len`. The reader moves `tail` after the copy.
pub fn Ring(comptime len: u32) type {
    if (!std.math.isPowerOfTwo(len)) @compileError("the counters wrap");
    return extern struct {
        head: u32,
        _head: [15]u32,
        tail: u32,
        _tail: [15]u32,
        data: [len]u8,
    };
}

pub const Mailbox = extern struct {
    magic: u32,
    version: u32,
    /// Not zero asks all harts to stop.
    stop: u32,
    _: [13]u32,
    requests: [harts]Request,
    replies: [harts]Reply,
    /// The console of the guest, to the host.
    output: Ring(4096),
    /// The console of the guest, from the host.
    input: Ring(256),
};

test "the layout that the host and the firmware agree on" {
    try std.testing.expectEqual(64, @sizeOf(Request));
    try std.testing.expectEqual(64, @sizeOf(Reply));
    try std.testing.expectEqual(64, @offsetOf(Mailbox, "requests"));
    try std.testing.expectEqual(320, @offsetOf(Mailbox, "replies"));
    try std.testing.expectEqual(576, @offsetOf(Mailbox, "output"));
    try std.testing.expectEqual(4800, @offsetOf(Mailbox, "input"));
    try std.testing.expectEqual(128, @offsetOf(Ring(256), "data"));
    try std.testing.expect(@sizeOf(Mailbox) <= size);
}
