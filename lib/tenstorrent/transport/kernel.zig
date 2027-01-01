//! The transport for a host: the tt-kmd driver of Linux.

const std = @import("std");
const linux = std.os.linux;
const uapi = @import("../uapi.zig");
const blackhole = @import("../blackhole.zig");
const mmio = @import("../mmio.zig");
const types = @import("types.zig");
const Coord = blackhole.Coord;
const Order = types.Order;
const Clock = types.Clock;
const Window = types.Window;
const HostBuffer = types.HostBuffer;
const window_size = types.window_size;
const large_window_size = types.large_window_size;
const LargeWindow = types.LargeWindow;

pub const Transport = struct {
    pub const Error = uapi.Error;
    pub const OpenError = uapi.Error || error{NotBlackhole};

    fd: linux.fd_t,
    info: uapi.DeviceInfo,
    window_id: u32,
    window: [*]align(std.heap.page_size_min) u8,
    mapped: ?Target = null,
    /// The write combined window of `writeBulk`.
    bulk: ?Bulk = null,
    /// The multicast windows of `writeAll`, one for each order and rectangle.
    casts: [2][blackhole.tensix_rectangles.len]?Bulk = @splat(@splat(null)),
    powered: bool = false,
    clock: Clock = .low,
    /// The card number in `/dev/tenstorrent`.
    index: u8 = 0,
    /// The files that hold tiles in reset at close.
    holds: [hold_max]Hold = undefined,
    hold_count: usize = 0,

    const Hold = struct { tile: Coord, fd: linux.fd_t };
    const hold_max = blackhole.tensix_tiles.len + blackhole.eth_tiles.len;
    const Target = struct { tile: Coord, base: u64 };
    const Bulk = struct { id: u32, memory: [*]align(std.heap.page_size_min) u8, mapped: ?Target = null };

    pub fn open(index: u8) OpenError!Transport {
        const fd = try openCard(index);
        errdefer _ = linux.close(fd);

        var info: uapi.DeviceInfo = .{};
        try uapi.call(fd, .get_device_info, &info);
        if (info.vendor_id != 0x1E52 or info.device_id != 0xB140) return error.NotBlackhole;

        var tlb: uapi.AllocateTlb = .{ .size = window_size };
        try uapi.call(fd, .allocate_tlb, &tlb);
        // Closing the file also frees the window.
        const window = try mapWindow(fd, tlb.mmap_offset_uc);

        return .{ .fd = fd, .index = index, .info = info, .window_id = tlb.id, .window = window };
    }

    fn openCard(index: u8) uapi.Error!linux.fd_t {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/tenstorrent/{d}", .{index}, 0) catch unreachable;
        // Without O_APPEND the card goes to high power until the file closes.
        const rc = linux.open(path, .{ .ACCMODE = .RDWR, .APPEND = true, .CLOEXEC = true }, 0);
        try uapi.check(rc);
        return @intCast(rc);
    }

    fn mapWindow(fd: linux.fd_t, mmap_offset: u64) uapi.Error![*]align(std.heap.page_size_min) u8 {
        const addr = linux.mmap(null, window_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, @intCast(mmap_offset));
        try uapi.check(addr);
        return @ptrFromInt(addr);
    }

    pub fn close(t: *Transport) void {
        for (t.holds[0..t.hold_count]) |hold| _ = linux.close(hold.fd);
        if (t.bulk) |bulk| _ = linux.munmap(bulk.memory, window_size);
        for (t.casts) |row| for (row) |cast| {
            if (cast) |c| _ = linux.munmap(c.memory, window_size);
        };
        _ = linux.munmap(t.window, window_size);
        _ = linux.close(t.fd);
        t.* = undefined;
    }

    pub inline fn readWindow(_: *const Transport, window: [*]const volatile u32, offset: usize, buf: []u8) void {
        mmio.read(window, offset, buf);
    }

    pub inline fn readWord(_: *const Transport, window: [*]const volatile u32, index: usize) [4]u8 {
        return std.mem.toBytes(window[index]);
    }

    pub inline fn writeWindow(_: *const Transport, window: [*]volatile u32, offset: usize, bytes: []const u8) void {
        mmio.write(window, offset, bytes);
    }

    pub inline fn writeVectors(_: *const Transport, window: [*]volatile mmio.Vector, offset: usize, bytes: []const u8) void {
        mmio.writeVectors(window, offset, bytes);
    }

    pub inline fn fence(_: *const Transport) void {
        mmio.fence();
    }

    pub fn isP150a(t: *const Transport) bool {
        return t.info.subsystem_id == 0x0040;
    }

    /// Claims the card for this `Device` until `close`, also after a crash. Another
    /// program that calls `claim` on the same card gets `error.CardInUse`. It does
    /// not stop a program that does not call it.
    pub fn claim(t: *Transport) error{ CardInUse, Unexpected }!void {
        return lockFile(t.fd);
    }

    pub fn lockFile(fd: linux.fd_t) error{ CardInUse, Unexpected }!void {
        return switch (linux.errno(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB))) {
            .SUCCESS => {},
            .AGAIN => error.CardInUse,
            else => error.Unexpected,
        };
    }

    /// Enables the compute tiles and card memory until `close`.
    pub fn powerOn(t: *Transport) (uapi.Error || error{NotP150a})!void {
        // The tile and memory bank tables are for this card only.
        if (!t.isP150a()) return error.NotP150a;
        try vote(t.fd, t.clock);
        t.powered = true;
    }

    pub fn setClock(t: *Transport, clock: Clock) (uapi.Error || error{NotPowered})!void {
        if (!t.powered) return error.NotPowered;
        try vote(t.fd, clock);
        t.clock = clock;
    }

    /// Asks for power until `fd` closes.
    fn vote(fd: linux.fd_t, clock: Clock) uapi.Error!void {
        var state: uapi.PowerState = .{ .validity = 3, .power_flags = powerFlags(clock) };
        try uapi.call(fd, .set_power_state, &state);
    }

    /// The driver holds the five cores of `tile` in reset when the card closes, also
    /// after a crash. Call `powerOn` first.
    pub fn holdCoresOnClose(t: *Transport, tile: Coord) (uapi.Error || error{NotPowered})!void {
        if (!blackhole.isTensix(tile)) return error.Unsupported;
        // At close the driver writes the tile before it drops the vote of the file.
        try t.checkPower(tile);
        try t.addHold(tile, blackhole.core_reset_mask);
    }

    /// The driver keeps one cleanup write for each open file, so each held tile
    /// takes a file of its own.
    pub fn addHold(t: *Transport, tile: Coord, soft_reset: u32) uapi.Error!void {
        for (t.holds[0..t.hold_count]) |hold| {
            if (hold.tile.x == tile.x and hold.tile.y == tile.y) return;
        }
        const fd = try openAbove(t.index, t.fd);
        errdefer _ = linux.close(fd);
        // The write at close needs the tile powered by this file.
        if (blackhole.isTensix(tile)) try vote(fd, .low);
        var cleanup: uapi.NocCleanup = .{
            .enabled = 1,
            .x = tile.x,
            .y = tile.y,
            .addr = blackhole.reg.soft_reset,
            .data = soft_reset,
        };
        try uapi.call(fd, .set_noc_cleanup, &cleanup);
        t.holds[t.hold_count] = .{ .tile = tile, .fd = fd };
        t.hold_count += 1;
    }

    /// At process exit the files with higher numbers close first, so a hold file
    /// resets its tile before the main file unpins host memory. Linux does this but
    /// does not promise it.
    fn openAbove(index: u8, lowest: linux.fd_t) uapi.Error!linux.fd_t {
        const fd = try openCard(index);
        defer _ = linux.close(fd);
        const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, @intCast(lowest + 1));
        try uapi.check(rc);
        return @intCast(rc);
    }

    /// Gives zeroed host memory of at least `size` bytes, pinned for the card. Each
    /// buffer takes one of 16 translation regions. Without an IOMMU the kernel can
    /// refuse a buffer of more than one page.
    pub fn allocHost(t: *Transport, size: usize) uapi.Error!HostBuffer {
        const len = std.mem.alignForward(usize, size, std.heap.pageSize());
        const address = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        try uapi.check(address);
        const bytes = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(address))[0..len];
        errdefer _ = linux.munmap(bytes.ptr, bytes.len);
        return t.mapHost(bytes);
    }

    /// Stop all cores that use `buffer` first. A core that runs can write to the
    /// address after this.
    pub fn freeHost(t: *Transport, buffer: HostBuffer) uapi.Error!void {
        defer _ = linux.munmap(buffer.bytes.ptr, buffer.bytes.len);
        try t.unmapHost(buffer);
    }

    /// Pins the buffer of another card for this card, so that the tiles of both use
    /// the same memory. Each card gets its own `noc_address`. `bytes` must be whole
    /// pages.
    pub fn mapHost(t: *Transport, bytes: []align(std.heap.page_size_min) u8) uapi.Error!HostBuffer {
        var pin: uapi.PinPages = .{
            .flags = uapi.pin_noc_dma,
            .virtual_address = @intFromPtr(bytes.ptr),
            .size = bytes.len,
        };
        try uapi.call(t.fd, .pin_pages, &pin);
        return .{ .bytes = bytes, .noc_address = pin.noc_address };
    }

    /// The reverse of `mapHost`. It does not free the memory. Stop the cores of this
    /// card that use it first.
    pub fn unmapHost(t: *Transport, buffer: HostBuffer) uapi.Error!void {
        var unpin: uapi.UnpinPages = .{ .virtual_address = @intFromPtr(buffer.bytes.ptr), .size = buffer.bytes.len };
        try uapi.call(t.fd, .unpin_pages, &unpin);
    }

    /// Lets the tiles of this card write to `tile` of the card `far`. The result is
    /// the address of `address` at `blackhole.pcie_tile` of this card. It is good to
    /// the end of its 2 MiB block. Close this card before `far`: a window of a
    /// closed card can point to a new target while this card still writes.
    /// Before a flag, read 4 bytes of the data back through its address.
    pub fn mapPeer(t: *Transport, far: *Transport, tile: Coord, address: u64) (uapi.Error || error{NotPowered})!u64 {
        try far.checkPower(tile);
        var tlb: uapi.AllocateTlb = .{ .size = window_size };
        try uapi.call(far.fd, .allocate_tlb, &tlb);
        errdefer {
            var unused: uapi.FreeTlb = .{ .id = tlb.id };
            uapi.call(far.fd, .free_tlb, &unused) catch {};
        }
        // Window N is at N times 2 MiB in BAR 0. The driver keeps window 201.
        if (tlb.id >= 201) return error.Unsupported;
        var mapped: ?Target = null;
        const offset = try far.point(tlb.id, &mapped, tile, address, .same_path);
        var peer: uapi.MapPeerBar = .{
            .peer_fd = @intCast(far.fd),
            .peer_bar_index = 0,
            .peer_bar_offset = tlb.id * window_size,
            .peer_bar_length = window_size,
        };
        try uapi.call(t.fd, .map_peer_bar, &peer);
        // Higher address bits select other paths in the PCIe tile.
        if (peer.dma_address >= 1 << 58) return error.Unsupported;
        return peer.dma_address + offset;
    }

    /// Maps the 4 GiB from `address` with write combining, so reads are slow.
    /// The card has 8 such windows.
    pub fn mapLarge(t: *Transport, tile: Coord, address: u64) (uapi.Error || error{ NotPowered, Unaligned })!LargeWindow {
        try t.checkPower(tile);
        if (address % large_window_size != 0) return error.Unaligned;
        var tlb: uapi.AllocateTlb = .{ .size = large_window_size };
        try uapi.call(t.fd, .allocate_tlb, &tlb);
        errdefer t.freeWindow(tlb.id);
        var mapped: ?Target = null;
        _ = try t.point(tlb.id, &mapped, tile, address, .same_path);
        const at = linux.mmap(null, large_window_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, t.fd, @intCast(tlb.mmap_offset_wc));
        try uapi.check(at);
        return .{ .memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(at))[0..large_window_size], .id = tlb.id };
    }

    /// Call this before `close`, which does not end the mapping.
    pub fn unmapLarge(t: *Transport, large: LargeWindow) void {
        _ = linux.munmap(large.memory.ptr, large.memory.len);
        t.freeWindow(large.id);
    }

    fn freeWindow(t: *Transport, id: u32) void {
        var unused: uapi.FreeTlb = .{ .id = id };
        uapi.call(t.fd, .free_tlb, &unused) catch {};
    }

    pub fn checkPower(t: *const Transport, tile: Coord) error{NotPowered}!void {
        // The vote of this file keeps the tiles on. Another file can close at any time.
        if (!t.powered and blackhole.needsPower(tile)) return error.NotPowered;
    }

    /// A new window with write combining.
    fn combinedWindow(t: *Transport) uapi.Error!Bulk {
        var tlb: uapi.AllocateTlb = .{ .size = window_size };
        try uapi.call(t.fd, .allocate_tlb, &tlb);
        errdefer {
            var unused: uapi.FreeTlb = .{ .id = tlb.id };
            uapi.call(t.fd, .free_tlb, &unused) catch {};
        }
        return .{ .id = tlb.id, .memory = try mapWindow(t.fd, tlb.mmap_offset_wc) };
    }

    /// A window with write combining that points at `address`.
    pub fn bulkMap(t: *Transport, tile: Coord, address: u64) Error!Window {
        if (t.bulk == null) t.bulk = try t.combinedWindow();
        const bulk = &t.bulk.?;
        return .{ .memory = bulk.memory, .offset = try t.point(bulk.id, &bulk.mapped, tile, address, .same_path) };
    }

    /// A multicast needs a clock on all tiles of its rectangle.
    pub fn checkMulticast(t: *const Transport) error{NotPowered}!void {
        if (!t.powered) return error.NotPowered;
    }

    /// The multicast window of one rectangle, at tile memory address 0. It never
    /// moves, and tile memory fits in it.
    pub fn castWindow(t: *Transport, order: Order, index: usize) Error![*]align(std.heap.page_size_min) u8 {
        const slot = &t.casts[@backingInt(order)][index];
        if (slot.*) |cast| return cast.memory;
        const cast = try t.combinedWindow();
        errdefer {
            _ = linux.munmap(cast.memory, window_size);
            var unused: uapi.FreeTlb = .{ .id = cast.id };
            uapi.call(t.fd, .free_tlb, &unused) catch {};
        }
        const rectangle = blackhole.tensix_rectangles[index];
        // Never use ordering 3 with multicast: all later reads then give 0 until a
        // reset. Ordering 1 is strict and ordering 2 is posted.
        var config: uapi.ConfigureTlb = .{
            .id = cast.id,
            .config = .{
                .addr = 0,
                .x_start = rectangle.start.x,
                .y_start = rectangle.start.y,
                .x_end = rectangle.end.x,
                .y_end = rectangle.end.y,
                .mcast = 1,
                .ordering = switch (order) {
                    .ordered => 1,
                    .posted => 2,
                },
            },
        };
        try uapi.call(t.fd, .configure_tlb, &config);
        slot.* = cast;
        return cast.memory;
    }

    /// The window for registers and tile memory, at `address`.
    pub fn map(t: *Transport, tile: Coord, address: u64) Error!Window {
        return .{ .memory = t.window, .offset = try t.point(t.window_id, &t.mapped, tile, address, .strict) };
    }

    const Mode = enum {
        /// Registers and tile memory. Each write waits for the one before.
        strict,
        /// Many writes at a time, all on one virtual channel. For card memory.
        same_path,
    };

    /// Points the window at `address` and returns the offset in the window.
    fn point(t: *Transport, id: u32, mapped: *?Target, tile: Coord, address: u64, mode: Mode) uapi.Error!usize {
        const offset = address % window_size;
        const base = address - offset;
        if (mapped.*) |m| {
            if (m.base == base and m.tile.x == tile.x and m.tile.y == tile.y) return @intCast(offset);
        }
        var config: uapi.ConfigureTlb = .{
            .id = id,
            .config = .{
                .addr = base,
                .x_end = tile.x,
                .y_end = tile.y,
                // Ordering 1 is strict, so register writes do not pass each other.
                .ordering = if (mode == .strict) 1 else 0,
                .static_vc = @intFromBool(mode == .same_path),
            },
        };
        mapped.* = null;
        try uapi.call(t.fd, .configure_tlb, &config);
        mapped.* = .{ .tile = tile, .base = base };
        return @intCast(offset);
    }
};

fn powerFlags(clock: Clock) u16 {
    const on = uapi.power_tensix_enable | uapi.power_mrisc_phy_wakeup;
    return switch (clock) {
        .low => on,
        .full => on | uapi.power_max_ai_clk,
    };
}

test "only the full clock sets the clock flag" {
    try std.testing.expectEqual(0b110, powerFlags(.low));
    try std.testing.expectEqual(0b111, powerFlags(.full));
}

test "a second open file cannot claim a claimed card" {
    const first: linux.fd_t = @intCast(linux.memfd_create("card", 0));
    defer _ = linux.close(first);
    var path_buf: [32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/self/fd/{d}", .{first}, 0);
    const second: linux.fd_t = @intCast(linux.open(path, .{ .ACCMODE = .RDWR }, 0));
    defer _ = linux.close(second);

    try Transport.lockFile(first);
    try Transport.lockFile(first);
    try std.testing.expectError(error.CardInUse, Transport.lockFile(second));
}

test {
    std.testing.refAllDecls(Transport);
}
