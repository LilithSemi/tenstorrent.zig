const std = @import("std");

pub const window_size = 2 * 1024 * 1024;

/// A position in a window that points into tile address space.
pub const Window = struct {
    memory: [*]align(std.heap.page_size_min) u8,
    offset: usize,
};

pub const large_window_size = 4 << 30;

/// A mapping of 4 GiB of tile address space.
pub const LargeWindow = struct {
    memory: []align(std.heap.page_size_min) u8,
    id: u32,
};

/// How `writeAll` sends data to the tiles.
/// The clock of the compute tiles that a `Device` asks for.
pub const Clock = enum {
    /// 800 MHz.
    low,
    /// 1350 MHz. The card draws much more power.
    full,
};

pub const Order = enum(u1) {
    /// Each write waits for all tiles. Slow.
    ordered,
    /// Fast. The hardware gives no order: a later write can reach a tile first.
    posted,
};

/// Host memory that tiles reach at `noc_address` through `blackhole.pcie_tile`.
pub const HostBuffer = struct {
    bytes: []align(std.heap.page_size_min) u8,
    noc_address: u64,
};
