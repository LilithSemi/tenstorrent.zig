//! The tt-kmd 2.7.0 ioctl interface.

const std = @import("std");
const linux = std.os.linux;

const magic = 0xFA;

pub const Nr = enum(u8) {
    get_device_info = 0,
    pin_pages = 7,
    map_peer_bar = 9,
    unpin_pages = 10,
    allocate_tlb = 11,
    free_tlb = 12,
    configure_tlb = 13,
    set_noc_cleanup = 14,
    set_power_state = 15,
};

pub const DeviceInfo = extern struct {
    in_output_size_bytes: u32 = @sizeOf(DeviceInfo) - @sizeOf(u32),
    output_size_bytes: u32 = 0,
    vendor_id: u16 = 0,
    device_id: u16 = 0,
    subsystem_vendor_id: u16 = 0,
    subsystem_id: u16 = 0,
    bus_dev_fn: u16 = 0,
    max_dma_buf_size_log2: u16 = 0,
    pci_domain: u16 = 0,
    reserved: u16 = 0,
};

pub const AllocateTlb = extern struct {
    size: u64,
    reserved: u64 = 0,
    id: u32 = 0,
    reserved0: u32 = 0,
    mmap_offset_uc: u64 = 0,
    mmap_offset_wc: u64 = 0,
    reserved1: u64 = 0,
};

pub const FreeTlb = extern struct { id: u32 };

pub const TlbConfig = extern struct {
    addr: u64,
    x_end: u16,
    y_end: u16,
    x_start: u16 = 0,
    y_start: u16 = 0,
    noc: u8 = 0,
    mcast: u8 = 0,
    ordering: u8 = 0,
    linked: u8 = 0,
    static_vc: u8 = 0,
    reserved0: [3]u8 = @splat(0),
    reserved1: [2]u32 = @splat(0),
};

pub const ConfigureTlb = extern struct {
    id: u32,
    reserved: u32 = 0,
    config: TlbConfig,
    out_reserved: u64 = 0,
};

pub const power_max_ai_clk: u16 = 1 << 0;
pub const power_mrisc_phy_wakeup: u16 = 1 << 1;
pub const power_tensix_enable: u16 = 1 << 2;

pub const PowerState = extern struct {
    argsz: u32 = @sizeOf(PowerState),
    flags: u32 = 0,
    reserved0: u8 = 0,
    /// Bits 0 to 3 give the number of valid power flags.
    validity: u8,
    power_flags: u16,
    power_settings: [14]u16 = @splat(0),
};

/// Maps a range of a PCIe BAR of another card, so that this card can reach it.
/// The mapping stays until the file closes.
pub const MapPeerBar = extern struct {
    peer_fd: u32,
    peer_bar_index: u32,
    peer_bar_offset: u32,
    peer_bar_length: u32,
    flags: u32 = 0,
    reserved0: u32 = 0,
    dma_address: u64 = 0,
    reserved1: u64 = 0,
};

/// A NoC write that the driver does when the file closes.
pub const NocCleanup = extern struct {
    argsz: u32 = @sizeOf(NocCleanup),
    flags: u32 = 0,
    enabled: u8,
    x: u8,
    y: u8,
    noc: u8 = 0,
    reserved0: u32 = 0,
    addr: u64,
    data: u64,
};

/// Asks for an address that tiles can use to reach the pinned pages.
pub const pin_noc_dma: u32 = 1 << 1;

pub const PinPages = extern struct {
    output_size_bytes: u32 = 16,
    flags: u32,
    virtual_address: u64,
    size: u64,
    physical_address: u64 = 0,
    noc_address: u64 = 0,
};

pub const UnpinPages = extern struct {
    virtual_address: u64,
    size: u64,
    reserved: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(PinPages) == 40);
    std.debug.assert(@sizeOf(UnpinPages) == 24);
    std.debug.assert(@sizeOf(DeviceInfo) == 24);
    std.debug.assert(@sizeOf(AllocateTlb) == 48);
    std.debug.assert(@sizeOf(TlbConfig) == 32);
    std.debug.assert(@sizeOf(ConfigureTlb) == 48);
    std.debug.assert(@sizeOf(PowerState) == 40);
    std.debug.assert(@sizeOf(NocCleanup) == 32);
}

pub const Error = error{ AccessDenied, DeviceGone, OutOfResources, Unsupported, Unexpected };

pub fn request(nr: Nr) u32 {
    return linux.IOCTL.IO(magic, @backingInt(nr));
}

pub fn check(rc: usize) Error!void {
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        .ACCES, .PERM => error.AccessDenied,
        .NOENT, .NODEV, .NXIO => error.DeviceGone,
        .NOMEM, .NOSPC => error.OutOfResources,
        .INVAL, .NOTTY, .OPNOTSUPP => error.Unsupported,
        else => error.Unexpected,
    };
}

pub fn call(fd: linux.fd_t, nr: Nr, arg: anytype) Error!void {
    try check(linux.ioctl(fd, request(nr), @intFromPtr(arg)));
}

test "request numbers carry the driver magic and no size" {
    try std.testing.expectEqual(@as(u32, 0xFA00), request(.get_device_info));
    try std.testing.expectEqual(@as(u32, 0xFA0D), request(.configure_tlb));
}

test "a missing card file maps to a gone device" {
    const no_entry: usize = @bitCast(-@as(isize, @backingInt(linux.E.NOENT)));
    try std.testing.expectError(error.DeviceGone, check(no_entry));
}

test "the cleanup request has the driver number" {
    try std.testing.expectEqual(@as(u32, 0xFA0E), request(.set_noc_cleanup));
    const cleanup: NocCleanup = .{ .enabled = 1, .x = 1, .y = 2, .addr = 0, .data = 0 };
    try std.testing.expectEqual(@as(u32, 32), cleanup.argsz);
}

test "the pin requests have the driver numbers and layouts" {
    try std.testing.expectEqual(@as(u32, 0xFA07), request(.pin_pages));
    try std.testing.expectEqual(@as(u32, 0xFA0A), request(.unpin_pages));
    const pin: PinPages = .{ .flags = pin_noc_dma, .virtual_address = 0, .size = 0 };
    try std.testing.expectEqual(@as(u32, 16), pin.output_size_bytes);
    try std.testing.expectEqual(24, @offsetOf(PinPages, "physical_address"));
    try std.testing.expectEqual(32, @offsetOf(PinPages, "noc_address"));
    try std.testing.expectEqual(24, @sizeOf(UnpinPages));
}

test "a failed call maps to an error" {
    var info: DeviceInfo = .{};
    try std.testing.expectError(error.Unexpected, call(-1, .get_device_info, &info));
}

test "the peer mapping request has the driver number and layout" {
    try std.testing.expectEqual(@as(u32, 0xFA09), request(.map_peer_bar));
    try std.testing.expectEqual(40, @sizeOf(MapPeerBar));
    try std.testing.expectEqual(24, @offsetOf(MapPeerBar, "dma_address"));
}
