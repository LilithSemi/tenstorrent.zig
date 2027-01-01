//! A transport for ttsim, the public simulator of Tenstorrent. A `Simulator` opens
//! `libttsim.so`, and then its `open` gives the cards. The library has one
//! state for each process, so there is one `Simulator` at a time.
//!
//! No time passes by itself. The chips run in `Simulator.advance`, and a little in
//! each read of a tile, so `Launcher.wait` works. The library ends the process with a message
//! when a program does something that the hardware does not define.

const std = @import("std");
const builtin = @import("builtin");
const blackhole = @import("../blackhole.zig");
const device = @import("../Device.zig");
const types = @import("types.zig");
const Coord = blackhole.Coord;
const Window = types.Window;
const HostBuffer = types.HostBuffer;
const window_size = types.window_size;

pub const Device = device.DeviceOn(Transport);

const Library = struct {
    init: *const fn () callconv(.c) void,
    exit: *const fn () callconv(.c) void,
    set_pci_dma_mem_callbacks: *const fn (*const fn (u64, [*]u8, u32) callconv(.c) void, *const fn (u64, [*]const u8, u32) callconv(.c) void) callconv(.c) void,
    pci_config_rd32: *const fn (u32, u32) callconv(.c) u32,
    pci_mem_rd_bytes: *const fn (u64, [*]u8, u32) callconv(.c) void,
    pci_mem_wr_bytes: *const fn (u64, [*]const u8, u32) callconv(.c) void,
    clock: *const fn (u32) callconv(.c) void,
};

const cards_max = 4;
/// The driver of a card keeps the last window of 2 MiB for itself.
const windows_max = 201;
const regions_max = 16;
/// The registers of window 0. Each window has three words.
const window_registers = 0x1FC0_0000;
/// The registers of the address translation to the host, in BAR 2.
const region_registers = 0x1000;
/// NoC addresses with this bit go through the translation regions.
const translated = 1 << 60;

const Card = struct {
    claimed: bool = false,
    filled: bool = false,
    bar0: u64 = 0,
    bar2: u64 = 0,
    /// The windows that open devices have.
    windows: [windows_max]bool = @splat(false),
    regions: [regions_max]?[]align(std.heap.page_size_min) u8 = @splat(null),
};

const Late = struct { due: u64, address: u64, size: u32, bytes: [16384]u8 };

/// The library calls `hostRead` and `hostWrite` without a context, so they find the
/// simulator here. It is null when no simulator runs.
var running: std.atomic.Value(?*Simulator) = .init(null);

/// All chips of one `libttsim.so`. The caller owns it. It must not move between
/// `init` and `deinit`, since the library and the open devices point to it. A lock
/// lets one thread at a time into the library.
pub const Simulator = struct {
    library: Library,
    handle: ?*anyopaque = null,
    /// See `Options`. Change it only while no thread is in the simulator.
    read_clocks: u32,
    peer_delay: u32,
    cards: [cards_max]Card = @splat(.{}),
    clocks: u64 = 0,
    busy: std.atomic.Value(bool) = .init(false),
    late: [64]?*Late = @splat(null),
    random: std.Random.DefaultPrng,

    pub const Options = struct {
        /// The clock cycles that pass in each read of a tile. On a card it is about 1000.
        read_clocks: u32 = 100,
        /// The most clock cycles that a write from one card to another takes. Such writes
        /// then land in any order, as the hardware gives none, and a read from the same
        /// card waits for them. Zero lets each write land at once.
        peer_delay: u32 = 0,
        /// For the times of the late writes.
        seed: u64 = 1,
    };

    pub const InitError = error{ AlreadyRunning, NoLibrary, NotBlackhole };

    /// Opens the library at `path`. The program must use libc.
    pub fn init(s: *Simulator, path: [*:0]const u8, options: Options) InitError!void {
        if (!builtin.link_libc) @compileError("the simulator needs libc");
        const handle = std.c.dlopen(path, .{ .NOW = true }) orelse return error.NoLibrary;
        errdefer _ = std.c.dlclose(handle);
        var library: Library = undefined;
        inline for (comptime std.meta.fieldNames(Library)) |name| {
            const symbol = std.c.dlsym(handle, "libttsim_" ++ name) orelse return error.NoLibrary;
            @field(library, name) = @ptrCast(@alignCast(symbol));
        }
        try s.start(library, options);
        s.handle = handle;
    }

    fn start(s: *Simulator, library: Library, options: Options) InitError!void {
        if (running.cmpxchgStrong(null, s, .acq_rel, .acquire) != null) return error.AlreadyRunning;
        errdefer running.store(null, .release);
        s.* = .{ .library = library, .read_clocks = options.read_clocks, .peer_delay = options.peer_delay, .random = .init(options.seed) };
        library.set_pci_dma_mem_callbacks(hostRead, hostWrite);
        library.init();
        errdefer library.exit();
        if (library.pci_config_rd32(0, 0) != 0xB140_1E52) return error.NotBlackhole;
        for (&s.cards, 0..) |*card, i| {
            const slot: u32 = @intCast(i << 3);
            if (library.pci_config_rd32(slot, 0) == 0xFFFF_FFFF) break;
            card.bar0 = bar(library, slot, 0x10);
            card.bar2 = bar(library, slot, 0x18);
        }
    }

    /// Close all devices first.
    pub fn deinit(s: *Simulator) void {
        for (s.cards) |card| std.debug.assert(std.mem.allEqual(bool, &card.windows, false));
        for (s.late) |slot| if (slot) |w| std.heap.page_allocator.destroy(w);
        s.library.exit();
        running.store(null, .release);
        // The tests run without libc and without a file.
        if (builtin.link_libc) {
            if (s.handle) |handle| _ = std.c.dlclose(handle);
        }
        s.* = undefined;
    }

    fn bar(library: Library, slot: u32, offset: u32) u64 {
        return @as(u64, library.pci_config_rd32(slot, offset + 4)) << 32 | (library.pci_config_rd32(slot, offset) & ~@as(u32, 0xF));
    }

    pub fn open(s: *Simulator, index: u8) Device.OpenError!Device {
        if (index >= cards_max or s.cards[index].bar0 == 0) return error.NoDevice;
        var t: Transport = .{ .simulator = s, .index = index };
        t.window = try t.newWindow();
        return .{ .t = t };
    }

    /// Runs all chips.
    pub fn advance(s: *Simulator, count: u32) void {
        s.lock();
        defer s.unlock();
        s.run(count);
    }

    /// The clock cycles since `init`.
    pub fn now(s: *Simulator) u64 {
        s.lock();
        defer s.unlock();
        return s.clocks;
    }

    fn lock(s: *Simulator) void {
        while (s.busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock(s: *Simulator) void {
        s.busy.store(false, .release);
    }

    fn run(s: *Simulator, count: u32) void {
        var left = count;
        while (left != 0) {
            const step = if (s.peer_delay == 0) left else @min(left, 64);
            s.library.clock(step);
            s.clocks += step;
            left -= step;
            for (&s.late) |*slot| if (slot.*) |w| if (w.due <= s.clocks) s.land(slot);
        }
    }

    fn land(s: *Simulator, slot: *?*Late) void {
        const w = slot.*.?;
        s.library.pci_mem_wr_bytes(w.address, &w.bytes, w.size);
        std.heap.page_allocator.destroy(w);
        slot.* = null;
    }

    fn landAll(s: *Simulator) void {
        for (&s.late) |*slot| if (slot.* != null) s.land(slot);
    }

    fn writePeer(s: *Simulator, address: u64, from: []const u8) void {
        const most = s.peer_delay;
        if (most == 0) return s.library.pci_mem_wr_bytes(address, from.ptr, @intCast(from.len));
        const slot = for (&s.late) |*slot| {
            if (slot.* == null) break slot;
        } else full: {
            s.landAll();
            break :full &s.late[0];
        };
        const w = std.heap.page_allocator.create(Late) catch @panic("no memory for a write between cards");
        w.* = .{ .due = s.clocks + s.random.random().uintAtMost(u32, most), .address = address, .size = @intCast(from.len), .bytes = undefined };
        @memcpy(w.bytes[0..from.len], from);
        slot.* = w;
    }

    /// The host memory at `address`, if a card pinned it.
    fn hostMemory(s: *const Simulator, address: u64, size: u32) ?[*]u8 {
        for (s.cards) |card| for (card.regions) |region| {
            const bytes = region orelse continue;
            const first = @intFromPtr(bytes.ptr);
            if (address >= first and size <= bytes.len and address - first <= bytes.len - size) return @ptrFromInt(address);
        };
        return null;
    }

    /// True for an address in the 2 MiB windows of a card.
    fn isPeer(s: *const Simulator, address: u64) bool {
        for (s.cards) |card| {
            if (card.bar0 != 0 and address >= card.bar0 and address - card.bar0 < 202 * window_size) return true;
        }
        return false;
    }
};

// The library calls these two in `clock`, so the thread that runs it has the lock.

fn hostRead(address: u64, out: [*]u8, size: u32) callconv(.c) void {
    const s = running.load(.acquire).?;
    if (s.hostMemory(address, size)) |from| {
        @memcpy(out[0..size], from[0..size]);
    } else if (s.isPeer(address)) {
        s.landAll();
        s.library.pci_mem_rd_bytes(address, out, size);
    } else std.debug.panic("a tile read {d} bytes at {x}, which is not pinned", .{ size, address });
}

fn hostWrite(address: u64, from: [*]const u8, size: u32) callconv(.c) void {
    const s = running.load(.acquire).?;
    if (s.hostMemory(address, size)) |to| {
        @memcpy(to[0..size], from[0..size]);
    } else if (s.isPeer(address)) {
        s.writePeer(address, from[0..size]);
    } else std.debug.panic("a tile wrote {d} bytes at {x}, which is not pinned", .{ size, address });
}

pub const Transport = struct {
    pub const Error = error{ OutOfMemory, Unsupported };
    pub const OpenError = error{ NoDevice, NotBlackhole } || Error;

    simulator: *Simulator,
    index: u8,
    claimed: bool = false,
    /// The windows of this device. `close` gives them back.
    windows: [windows_max]bool = @splat(false),
    /// The window of `map`.
    window: u32 = undefined,
    mapped: ?Target = null,
    bulk: ?Bulk = null,
    casts: [2][blackhole.tensix_rectangles.len]?Window = @splat(@splat(null)),
    powered: bool = false,
    holds: [blackhole.tensix_tiles.len + blackhole.eth_tiles.len]Hold = undefined,
    hold_count: usize = 0,

    const Target = struct { tile: Coord, base: u64 };
    const Bulk = struct { id: u32, mapped: ?Target = null };
    const Hold = struct { tile: Coord, soft_reset: u32 };

    // The pointer of a window is its bus address. Nothing else can use it.

    pub fn readWindow(t: *const Transport, window: [*]const volatile u32, offset: usize, buf: []u8) void {
        const s = t.simulator;
        s.lock();
        defer s.unlock();
        s.run(s.read_clocks);
        if (buf.len != 0) s.library.pci_mem_rd_bytes(@intFromPtr(window) + offset, buf.ptr, @intCast(buf.len));
    }

    pub fn readWord(t: *const Transport, window: [*]const volatile u32, index: usize) [4]u8 {
        var bytes: [4]u8 = undefined;
        t.readWindow(window, 4 * index, &bytes);
        return bytes;
    }

    pub fn writeWindow(t: *const Transport, window: [*]volatile u32, offset: usize, bytes: []const u8) void {
        const s = t.simulator;
        s.lock();
        defer s.unlock();
        if (bytes.len != 0) s.library.pci_mem_wr_bytes(@intFromPtr(window) + offset, bytes.ptr, @intCast(bytes.len));
    }

    pub fn writeVectors(t: *const Transport, window: [*]volatile @Vector(16, u8), offset: usize, bytes: []const u8) void {
        t.writeWindow(@ptrCast(window), offset, bytes);
    }

    pub fn fence(_: *const Transport) void {}

    pub fn close(t: *Transport) void {
        for (t.holds[0..t.hold_count]) |hold| {
            const at = t.map(hold.tile, blackhole.reg.soft_reset) catch unreachable;
            t.writeWindow(@ptrCast(at.memory), at.offset, std.mem.asBytes(&hold.soft_reset));
        }
        const s = t.simulator;
        s.lock();
        defer s.unlock();
        const card = t.cardOf();
        if (t.claimed) card.claimed = false;
        for (t.windows, &card.windows) |own, *used| if (own) {
            used.* = false;
        };
        t.* = undefined;
    }

    fn cardOf(t: *const Transport) *Card {
        return &t.simulator.cards[t.index];
    }

    pub fn isP150a(_: *const Transport) bool {
        return true;
    }

    pub fn claim(t: *Transport) error{ CardInUse, Unexpected }!void {
        t.simulator.lock();
        defer t.simulator.unlock();
        if (t.claimed) return;
        const card = t.cardOf();
        if (card.claimed) return error.CardInUse;
        card.claimed = true;
        t.claimed = true;
    }

    /// The first call for a card fills its tile memory. A real card has old data
    /// there, and the simulator has zeros, which hide a read of a word that
    /// nobody wrote.
    pub fn powerOn(t: *Transport) (Error || error{NotP150a})!void {
        t.powered = true;
        const card = t.cardOf();
        if (card.filled) return;
        const fill: [64 * 1024]u8 = @splat(0xA5);
        for (0..blackhole.tensix_rectangles.len) |i| {
            const window = try t.castWindow(.ordered, i);
            for (0..blackhole.l1_size / fill.len) |k| t.writeWindow(@ptrCast(window), k * fill.len, &fill);
        }
        card.filled = true;
    }

    /// The simulator has no time in seconds, so the clock changes nothing.
    pub fn setClock(t: *Transport, _: types.Clock) error{NotPowered}!void {
        if (!t.powered) return error.NotPowered;
    }

    pub fn holdCoresOnClose(t: *Transport, tile: Coord) (Error || error{NotPowered})!void {
        if (!blackhole.isTensix(tile)) return error.Unsupported;
        try t.checkPower(tile);
        try t.addHold(tile, blackhole.core_reset_mask);
    }

    pub fn addHold(t: *Transport, tile: Coord, soft_reset: u32) Error!void {
        for (t.holds[0..t.hold_count]) |hold| {
            if (hold.tile.x == tile.x and hold.tile.y == tile.y) return;
        }
        t.holds[t.hold_count] = .{ .tile = tile, .soft_reset = soft_reset };
        t.hold_count += 1;
    }

    pub fn allocHost(t: *Transport, size: usize) Error!HostBuffer {
        const len = std.mem.alignForward(usize, size, std.heap.pageSize());
        const bytes = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), len);
        errdefer std.heap.page_allocator.free(bytes);
        @memset(bytes, 0);
        return t.mapHost(bytes);
    }

    pub fn freeHost(t: *Transport, buffer: HostBuffer) Error!void {
        try t.unmapHost(buffer);
        std.heap.page_allocator.free(buffer.bytes);
    }

    /// A multiple of 4 GiB is inside each buffer of more than one page, so a program
    /// that drops a carry fails here.
    pub fn mapHost(t: *Transport, bytes: []align(std.heap.page_size_min) u8) Error!HostBuffer {
        const card = t.cardOf();
        const i = for (card.regions, 0..) |region, i| {
            if (region == null) break i;
        } else return error.OutOfMemory;
        const page = std.heap.pageSize();
        const below = std.mem.alignBackward(usize, bytes.len / 2, page);
        const base = (@as(u64, i) + 1 << 36) - below;
        const limit = base + bytes.len - 1;
        const target = @intFromPtr(bytes.ptr);
        card.regions[i] = bytes;
        t.setRegion(i, .base, base);
        t.regionWord(i, 0x10, @truncate(limit));
        t.regionWord(i, 0x20, @truncate(limit >> 32));
        t.setRegion(i, .target, target);
        t.regionWord(i, 0x00, 1 << 13);
        t.regionWord(i, 0x04, 1 << 31);
        return .{ .bytes = bytes, .noc_address = translated | base };
    }

    pub fn unmapHost(t: *Transport, buffer: HostBuffer) Error!void {
        for (&t.cardOf().regions, 0..) |*region, i| {
            const bytes = region.* orelse continue;
            if (bytes.ptr != buffer.bytes.ptr) continue;
            t.regionWord(i, 0x04, 0);
            region.* = null;
            return;
        }
        return error.Unsupported;
    }

    fn setRegion(t: *Transport, region: usize, field: enum(u32) { base = 0x08, target = 0x14 }, value: u64) void {
        t.regionWord(region, @backingInt(field), @truncate(value));
        t.regionWord(region, @backingInt(field) + 4, @truncate(value >> 32));
    }

    fn regionWord(t: *Transport, region: usize, offset: u32, value: u32) void {
        t.simulator.lock();
        defer t.simulator.unlock();
        t.simulator.library.pci_mem_wr_bytes(t.cardOf().bar2 + region_registers + region * 0x200 + offset, std.mem.asBytes(&value), 4);
    }

    pub fn mapPeer(t: *Transport, far: *Transport, tile: Coord, address: u64) (Error || error{NotPowered})!u64 {
        _ = t;
        try far.checkPower(tile);
        const id = try far.newWindow();
        var mapped: ?Target = null;
        const offset = far.point(id, &mapped, tile, address);
        return @intFromPtr(far.windowAt(id)) + offset;
    }

    pub fn mapLarge(_: *Transport, _: Coord, _: u64) (Error || error{ NotPowered, Unaligned })!types.LargeWindow {
        return error.Unsupported;
    }

    pub fn unmapLarge(_: *Transport, _: types.LargeWindow) void {}

    pub fn checkPower(t: *const Transport, tile: Coord) error{NotPowered}!void {
        if (!t.powered and blackhole.needsPower(tile)) return error.NotPowered;
    }

    pub fn checkMulticast(t: *const Transport) error{NotPowered}!void {
        if (!t.powered) return error.NotPowered;
    }

    pub fn bulkMap(t: *Transport, tile: Coord, address: u64) Error!Window {
        if (t.bulk == null) t.bulk = .{ .id = try t.newWindow() };
        const bulk = &t.bulk.?;
        return .{ .memory = t.windowAt(bulk.id), .offset = t.point(bulk.id, &bulk.mapped, tile, address) };
    }

    pub fn castWindow(t: *Transport, order: types.Order, index: usize) Error![*]align(std.heap.page_size_min) u8 {
        const slot = &t.casts[@backingInt(order)][index];
        if (slot.* == null) {
            const id = try t.newWindow();
            const r = blackhole.tensix_rectangles[index];
            const corners = @as(u32, r.end.x) << 11 | @as(u32, r.end.y) << 17 | @as(u32, r.start.x) << 23 | @as(u32, r.start.y) << 29;
            const ordering: u32 = switch (order) {
                .ordered => 1,
                .posted => 2,
            };
            t.setWindow(id, .{ 0, corners, @as(u32, r.start.y) >> 3 | 1 << 5 | ordering << 6 });
            slot.* = .{ .memory = t.windowAt(id), .offset = 0 };
        }
        return slot.*.?.memory;
    }

    pub fn map(t: *Transport, tile: Coord, address: u64) Error!Window {
        return .{ .memory = t.windowAt(t.window), .offset = t.point(t.window, &t.mapped, tile, address) };
    }

    fn newWindow(t: *Transport) Error!u32 {
        t.simulator.lock();
        defer t.simulator.unlock();
        for (&t.cardOf().windows, &t.windows, 0..) |*used, *own, id| {
            if (used.*) continue;
            used.* = true;
            own.* = true;
            return @intCast(id);
        }
        return error.Unsupported;
    }

    fn windowAt(t: *const Transport, id: u32) [*]align(std.heap.page_size_min) u8 {
        return @ptrFromInt(t.cardOf().bar0 + @as(u64, id) * window_size);
    }

    fn point(t: *Transport, id: u32, mapped: *?Target, tile: Coord, address: u64) usize {
        const offset = address % window_size;
        const base = address - offset;
        if (mapped.*) |m| {
            if (m.base == base and m.tile.x == tile.x and m.tile.y == tile.y) return @intCast(offset);
        }
        const block = base / window_size;
        t.setWindow(id, .{ @truncate(block), @as(u32, @intCast(block >> 32)) | @as(u32, tile.x) << 11 | @as(u32, tile.y) << 17, 1 << 6 });
        mapped.* = .{ .tile = tile, .base = base };
        return @intCast(offset);
    }

    fn setWindow(t: *Transport, id: u32, words: [3]u32) void {
        t.simulator.lock();
        defer t.simulator.unlock();
        for (words, 0..) |word, i| {
            t.simulator.library.pci_mem_wr_bytes(t.cardOf().bar0 + window_registers + 12 * id + 4 * i, std.mem.asBytes(&word), 4);
        }
    }
};

/// Stands in for the library: the windows of card 0 and 64 bytes of each tile in
/// the first column.
const FakeLibrary = struct {
    simulator: Simulator,
    windows: [202][3]u32,
    memory: [blackhole.tensix_rectangles[0].end.y + 1][64]u8,

    const bar0 = 0x1_0000_0000;
    const library: Library = .{ .init = nothing, .exit = nothing, .set_pci_dma_mem_callbacks = callbacks, .pci_config_rd32 = config, .pci_mem_rd_bytes = read, .pci_mem_wr_bytes = write, .clock = clock };

    fn start(f: *FakeLibrary) !void {
        f.windows = @splat(@splat(0));
        f.memory = @splat(@splat(0));
        try f.simulator.start(library, .{});
        f.simulator.cards[0].filled = true;
    }

    /// The functions of a library have no context here too.
    fn current() *FakeLibrary {
        return @alignCast(@fieldParentPtr("simulator", running.load(.acquire).?));
    }

    fn nothing() callconv(.c) void {}

    fn callbacks(_: *const fn (u64, [*]u8, u32) callconv(.c) void, _: *const fn (u64, [*]const u8, u32) callconv(.c) void) callconv(.c) void {}

    /// Card 0 is the only one.
    fn config(slot: u32, offset: u32) callconv(.c) u32 {
        if (slot != 0) return 0xFFFF_FFFF;
        return switch (offset) {
            0 => 0xB140_1E52,
            0x14 => bar0 >> 32,
            else => 0,
        };
    }

    fn at(f: *FakeLibrary, address: u64) [*]u8 {
        const tile = f.windows[(address - bar0) / window_size][1] >> 17 & 63;
        return f.memory[tile][address % 64 ..].ptr;
    }

    fn read(address: u64, out: [*]u8, size: u32) callconv(.c) void {
        @memcpy(out[0..size], current().at(address));
    }

    fn write(address: u64, from: [*]const u8, size: u32) callconv(.c) void {
        const f = current();
        const offset = address - bar0;
        if (offset < window_registers) return @memcpy(f.at(address), from[0..size]);
        const word = (offset - window_registers) / 4;
        f.windows[word / 3][word % 3] = std.mem.readInt(u32, from[0..4], .little);
    }

    fn clock(_: u32) callconv(.c) void {}
};

test "two devices on one card write to their own tiles" {
    var fake: FakeLibrary = undefined;
    try fake.start();
    defer fake.simulator.deinit();
    const one = blackhole.tensix_tiles[0];
    const two = blackhole.tensix_tiles[1];
    var a = try fake.simulator.open(0);
    defer a.close();
    var b = try fake.simulator.open(0);
    defer b.close();
    try a.powerOn();
    try b.powerOn();

    try a.write(one, 0, "aaaa");
    try b.write(two, 0, "bbbb");
    try a.write(one, 4, "cccc");
    try std.testing.expectEqualStrings("aaaacccc", fake.memory[one.y][0..8]);
    try std.testing.expectEqualStrings("bbbb\x00\x00\x00\x00", fake.memory[two.y][0..8]);

    try a.writeBulk(one, 16, "0123456789abcdef");
    try b.writeBulk(two, 16, "ABCDEFGHIJKLMNOP");
    try a.writeBulk(one, 32, "fedcba9876543210");
    try std.testing.expectEqualStrings("0123456789abcdeffedcba9876543210", fake.memory[one.y][16..48]);
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOP", fake.memory[two.y][16..32]);
}

test "a closed device gives its windows back" {
    var fake: FakeLibrary = undefined;
    try fake.start();
    defer fake.simulator.deinit();
    const tile = blackhole.tensix_tiles[0];
    for (0..300) |_| {
        var device_ = try fake.simulator.open(0);
        defer device_.close();
        try device_.powerOn();
        try device_.writeBulk(tile, 0, "0123456789abcdef");
    }
}

test "only the device with the claim ends it" {
    var fake: FakeLibrary = undefined;
    try fake.start();
    defer fake.simulator.deinit();
    var a = try fake.simulator.open(0);
    try a.claim();
    // The same open card can claim again, as with the kernel driver.
    try a.claim();
    var b = try fake.simulator.open(0);
    try std.testing.expectError(error.CardInUse, b.claim());
    b.close();
    var c = try fake.simulator.open(0);
    defer c.close();
    try std.testing.expectError(error.CardInUse, c.claim());
    a.close();
    try c.claim();
}

test "a second simulator in the process is an error until the first one ends" {
    var first: FakeLibrary = undefined;
    try first.start();
    var second: FakeLibrary = undefined;
    try std.testing.expectError(error.AlreadyRunning, second.start());
    // The first one still works.
    var device_ = try first.simulator.open(0);
    try device_.powerOn();
    try device_.write(blackhole.tensix_tiles[0], 0, "aaaa");
    try std.testing.expectEqualStrings("aaaa", first.memory[blackhole.tensix_tiles[0].y][0..4]);
    device_.close();
    first.simulator.deinit();
    try second.start();
    second.simulator.deinit();
}

test "time passes in reads and in advance" {
    var fake: FakeLibrary = undefined;
    try fake.start();
    defer fake.simulator.deinit();
    fake.simulator.read_clocks = 7;
    var device_ = try fake.simulator.open(0);
    defer device_.close();
    try device_.powerOn();
    fake.simulator.advance(100);
    var bytes: [4]u8 = undefined;
    try device_.read(blackhole.tensix_tiles[0], 0, &bytes);
    try std.testing.expectEqual(107, fake.simulator.now());
}

test "a card that the simulator does not have is an error" {
    var fake: FakeLibrary = undefined;
    try fake.start();
    defer fake.simulator.deinit();
    for ([_]u8{ 1, cards_max }) |index| try std.testing.expectError(error.NoDevice, fake.simulator.open(index));
}
